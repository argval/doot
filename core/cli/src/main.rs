//! doot-cli: runs the full caption pipeline on a WAV file against the real
//! Gemini Live, OpenAI Realtime or Sarvam service, at real-time speed, and prints
//! every event with a timestamp. Provider keys come from a repo-root `.env`.
//! With `--reference` it also scores the result, so changes can be compared.
//! `bench` runs a folder of clips through several services and prints one table.
//! `timing` scores the times of an exported subtitle file offline.

mod timing;

use clap::{Parser, Subcommand, ValueEnum};
use doot_core::history::{self, ExportFormat, HistorySession};
use doot_core::openai::OpenAiRealtime;
use doot_core::sarvam::SarvamRealtime;
use doot_core::{CONNECTED, CaptionEvent, CaptionListener, Engine, EngineConfig, Secret, TranslationStatus};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use timing::{Cue, TimingScore};

#[derive(Parser)]
#[command(about = "Live caption engine command line tool")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run a WAV file through the full pipeline in real time.
    Transcribe(TranscribeArgs),
    /// Run every WAV in a folder through several services and print one comparison table.
    Bench(BenchArgs),
    /// Score the caption times of a subtitle file against a reference subtitle file. Offline and free.
    Timing(TimingArgs),
}

/// Settings that `transcribe` and `bench` share.
#[derive(clap::Args)]
struct Shared {
    /// Source language code, or "auto".
    #[arg(long, default_value = "auto")]
    src: String,
    /// Target language code, or "none" for transcription only.
    #[arg(long, default_value = "none")]
    dst: String,
    #[arg(long, env = "GEMINI_API_KEY", hide_env_values = true)]
    api_key: Option<String>,
    #[arg(long, env = "OPENAI_API_KEY", hide_env_values = true)]
    openai_key: Option<String>,
    #[arg(long, env = "SARVAM_API_KEY", hide_env_values = true)]
    sarvam_key: Option<String>,
    /// Replaces the provider's default model.
    #[arg(long, env = "GEMINI_MODEL")]
    model: Option<String>,
    /// Size of the audio chunks pushed to the engine.
    #[arg(long, default_value_t = 50)]
    chunk_ms: u32,
    /// "What's playing?" hint, such as a show or match name.
    #[arg(long, default_value = "")]
    hint: String,
    /// Names and terms spelled right, comma-separated: "Kylian Mbappé,Vinícius". Gemini and Sarvam only.
    #[arg(long, default_value = "")]
    glossary: String,
    /// Doot relay base URL (https, or http for localhost). Sends through the relay with the
    /// session token in DOOT_TOKEN instead of a provider key.
    #[arg(long, value_parser = relay_url)]
    relay: Option<String>,
    /// The Doot session token for `--relay`.
    #[arg(long, env = "DOOT_TOKEN", hide_env_values = true)]
    doot_token: Option<String>,
    /// Gemini with `--dst`: Transcribe Live, then text translation of each line, instead of Live Translate.
    #[arg(long)]
    text_translate: bool,
}

/// Checks `--relay` with the same rule as the app (see `doot_core::relay::check_url`).
fn relay_url(url: &str) -> Result<String, String> {
    doot_core::relay::check_url(url).ok_or_else(|| "must be an https URL (http only for localhost) with no query, fragment, or credentials".into())
}

impl Shared {
    /// The key for a provider (`None` when missing or empty) and the name of its variable.
    /// With `--relay` every provider uses the Doot session token.
    fn key(&self, provider: Provider) -> (Option<&str>, &'static str) {
        let (key, name) = match provider {
            _ if self.relay.is_some() => (&self.doot_token, "DOOT_TOKEN"),
            Provider::Gemini => (&self.api_key, "GEMINI_API_KEY"),
            Provider::Openai => (&self.openai_key, "OPENAI_API_KEY"),
            Provider::Sarvam => (&self.sarvam_key, "SARVAM_API_KEY"),
        };
        (key.as_deref().filter(|k| !k.is_empty()), name)
    }
}

#[derive(clap::Args)]
struct TranscribeArgs {
    #[arg(long)]
    wav: PathBuf,
    /// The speech service to compare.
    #[arg(long, value_enum, default_value_t = Provider::Gemini)]
    provider: Provider,
    #[command(flatten)]
    shared: Shared,
    /// Save the session to this History folder.
    #[arg(long)]
    history_dir: Option<PathBuf>,
    /// Text file with the correct caption text. Prints the word error rate.
    /// For translation, it must be the expected translation, which scores more noisily.
    #[arg(long)]
    reference: Option<PathBuf>,
}

#[derive(clap::Args)]
struct BenchArgs {
    /// Folder of clips. `<name>.wav` is a clip. `<name>.txt` is its reference text and
    /// `<name>.srt` or `<name>.vtt` its reference subtitles (all optional).
    #[arg(long)]
    dir: PathBuf,
    /// Services to compare, such as `gemini,openai`. Default: every service with a key.
    #[arg(long, value_enum, value_delimiter = ',')]
    providers: Vec<Provider>,
    #[command(flatten)]
    shared: Shared,
    /// Also write the table to this Markdown file.
    #[arg(long)]
    out: Option<PathBuf>,
}

#[derive(clap::Args)]
struct TimingArgs {
    /// Subtitle file to score (SRT or WebVTT).
    #[arg(long)]
    result: PathBuf,
    /// Subtitle file with the correct times (SRT or WebVTT).
    #[arg(long)]
    reference: PathBuf,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum Provider {
    Gemini,
    Openai,
    Sarvam,
}

impl Provider {
    fn name(self) -> String {
        self.to_possible_value().map(|v| v.get_name().to_owned()).unwrap_or_default()
    }
}

/// Prints events as they arrive (when `verbose`) and tracks what the CLI needs to know to stop and to score.
struct Printer {
    start: Instant,
    translating: bool,
    verbose: bool,
    state: Mutex<State>,
}
#[derive(Default)]
struct State {
    last_event: Option<Instant>,
    finals: usize,
    errors: usize,
    connected: bool,
    /// When the first caption text and the last finished line arrived.
    first_text: Option<Instant>,
    last_final: Option<Instant>,
    /// The caption line on screen per segment, and its finished text.
    shown: HashMap<u64, String>,
    finished: Vec<(u64, String)>,
    /// Words that were shown and then replaced (doot-legacy's "erasure").
    erased_words: usize,
    /// The committed (stable) part of the line on screen per segment.
    stable: HashMap<u64, String>,
    /// Words that were shown as committed and then replaced by a later event or the final.
    stable_erased_words: usize,
}

impl State {
    /// Puts `committed` + `tentative` on screen for the segment and counts the words it replaced.
    fn show(&mut self, segment: u64, committed: &str, tentative: &str, done: bool) {
        let now = Instant::now();
        let text = format!("{committed}{tentative}");
        if !text.is_empty() {
            self.first_text.get_or_insert(now);
        }
        if done {
            self.last_final = Some(now);
        }
        let before = self.shown.insert(segment, text.clone()).unwrap_or_default();
        self.erased_words += erased_suffix(&words(&before), &words(&text));
        let stable_before = self.stable.insert(segment, committed.to_owned()).unwrap_or_default();
        self.stable_erased_words += erased_suffix(&words(&stable_before), &words(&text));
        if done {
            self.finished.push((segment, text));
        }
    }
}

impl CaptionListener for Printer {
    fn on_event(&self, event: CaptionEvent) {
        let t = self.start.elapsed().as_secs_f64();
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.last_event = Some(Instant::now());
        let line = match &event {
            CaptionEvent::SourcePartial { segment, committed, tentative } => {
                if !self.translating {
                    s.show(*segment, committed, tentative, false);
                }
                format!("[{t:7.3}s] SourcePartial #{segment}  {committed}{}", if tentative.is_empty() { String::new() } else { format!(" ⟨{tentative}⟩") })
            }
            CaptionEvent::SourceFinal { segment, text } => {
                s.finals += 1;
                if !self.translating {
                    s.show(*segment, text, "", true);
                }
                format!("[{t:7.3}s] SourceFinal   #{segment}  {text}")
            }
            CaptionEvent::Translation { segment, committed, tentative, status, revision } => {
                if *status != TranslationStatus::Unavailable {
                    s.show(*segment, committed, tentative, *status == TranslationStatus::Final);
                }
                format!("[{t:7.3}s] Translation   #{segment} r{revision} {status:?}  {committed}{tentative}")
            }
            CaptionEvent::SpeakerLayout { segment, parts } => format!("[{t:7.3}s] SpeakerLayout #{segment}  {} parts", parts.len()),
            CaptionEvent::Speaker { segment, speaker } => format!("[{t:7.3}s] Speaker       #{segment}  {speaker}"),
            CaptionEvent::Context { title, names } => format!("[{t:7.3}s] Context       {title}  ({names} names)"),
            CaptionEvent::Status { message } => {
                s.connected |= message == CONNECTED;
                format!("[{t:7.3}s] Status        {message}")
            }
            CaptionEvent::Error { message } => {
                s.errors += 1;
                format!("[{t:7.3}s] ERROR         {message}")
            }
            CaptionEvent::Account { problem } => {
                s.errors += 1;
                format!("[{t:7.3}s] ACCOUNT       {problem}")
            }
        };
        if self.verbose {
            println!("{line}");
        }
    }
}

fn main() -> ExitCode {
    // Loads the nearest `.env` (current dir or a parent). Missing file is fine.
    let _ = dotenvy::dotenv();
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "warn,doot_core=info".into()))
        .with_target(false)
        .compact()
        .init();
    match run(Cli::parse()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("error: {message}");
            ExitCode::FAILURE
        }
    }
}

fn run(cli: Cli) -> Result<(), String> {
    match cli.command {
        Command::Transcribe(args) => {
            let clip = ClipInput { wav: &args.wav, reference: args.reference.as_deref(), history_dir: args.history_dir.clone(), keep_session: false };
            print_score(&run_clip(&args.shared, args.provider, &clip, true)?);
            Ok(())
        }
        Command::Bench(args) => bench(&args),
        Command::Timing(args) => {
            let (result, reference) = (timing::read_cues(&args.result)?, timing::read_cues(&args.reference)?);
            println!("{}", timing::score(&result, &reference).report());
            Ok(())
        }
    }
}

/// What to run for one clip. `keep_session` loads the History session the run wrote (needs `history_dir`).
struct ClipInput<'a> {
    wav: &'a Path,
    reference: Option<&'a Path>,
    history_dir: Option<PathBuf>,
    keep_session: bool,
}

/// How many reference words a run had and how many errors it made against them.
#[derive(Clone, Copy)]
struct Reference {
    words: usize,
    errors: usize,
}

/// Seconds after the first and the last audible sample that the first text and the last finished line arrived.
#[derive(Clone, Copy)]
struct Lag {
    first_text: Option<Duration>,
    end: Option<Duration>,
}

/// The result of one clip on one provider.
struct Score {
    /// The final words, in segment order.
    result: Vec<String>,
    erased_words: usize,
    /// Of `erased_words`, those that were shown as committed (stable) first.
    stable_erased_words: usize,
    /// `None` when the clip has no audible speech.
    lag: Option<Lag>,
    reference: Option<Reference>,
    segments: usize,
    errors: usize,
    /// The History session this run wrote, when the caller asked for it.
    session: Option<HistorySession>,
    /// Filled by `bench` when the clip has a reference subtitle file.
    timing: Option<TimingScore>,
    /// From the start of the engine to the first audio of the clip. History times count from
    /// the start of the engine, so they are late by this much against clip times.
    feed_offset: Duration,
}

/// Runs one clip through one provider at real time and returns its score. Prints the events when `verbose`.
fn run_clip(shared: &Shared, provider: Provider, input: &ClipInput, verbose: bool) -> Result<Score, String> {
    let dst = (shared.dst != "none").then(|| shared.dst.clone());
    let (key, name) = shared.key(provider);
    let key = key.ok_or(format!("missing {name}"))?;

    let (samples, rate) = read_wav(input.wav)?;
    let reference = match input.reference {
        Some(path) => Some(std::fs::read_to_string(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?),
        None => None,
    };
    let mut config = EngineConfig::new(&shared.src, dst, Secret::new(key.to_owned()));
    let translating = config.dst_lang.is_some();
    config.model = shared.model.clone();
    config.history_dir = input.history_dir.clone();
    config.context_hint = doot_core::config::normalize_hint(&shared.hint);
    config.glossary = doot_core::config::clean_glossary(&shared.glossary.split(',').collect::<Vec<_>>());
    config.relay = shared.relay.clone();
    config.text_translation = shared.text_translate;

    let printer = Arc::new(Printer { start: Instant::now(), translating, verbose, state: Mutex::new(State::default()) });
    let state = || printer.state.lock().unwrap_or_else(|e| e.into_inner());
    let created = Instant::now();
    let engine = match provider {
        Provider::Gemini => Engine::new(config, printer.clone()),
        Provider::Openai => {
            let provider = OpenAiRealtime::new(&config);
            Engine::with_provider(config, printer.clone(), provider)
        }
        Provider::Sarvam => {
            let provider = SarvamRealtime::new(&config);
            Engine::with_provider(config, printer.clone(), provider)
        }
    }
    .map_err(|e| e.to_string())?;
    if verbose {
        println!("feeding {:.1}s of audio ({} Hz) in {} ms chunks, real time", samples.len() as f64 / f64::from(rate), rate, shared.chunk_ms);
    }

    // Like the app, start feeding audio once the session is up, so the
    // connection time does not eat the first words or distort the latency numbers.
    let connect_wait = Instant::now();
    while !state().connected {
        if state().errors > 0 || connect_wait.elapsed() > Duration::from_secs(15) {
            engine.stop();
            return Err(format!("the service did not connect (check {name}, the model, and the network)"));
        }
        std::thread::sleep(Duration::from_millis(50));
    }

    // Real-time pacing against a fixed schedule, so sleep jitter does not accumulate.
    let chunk = (u64::from(rate) * u64::from(shared.chunk_ms) / 1000).max(1) as usize;
    let tail = vec![0.0f32; (rate as usize) * 3]; // silence lets the service end the last utterance
    let start = Instant::now();
    let mut sent = 0usize;
    for part in samples.chunks(chunk).chain(tail.chunks(chunk)) {
        engine.push_audio(part.to_vec(), rate);
        sent += part.len();
        let due = start + Duration::from_secs_f64(sent as f64 / f64::from(rate));
        std::thread::sleep(due.saturating_duration_since(Instant::now()));
    }

    // Captions trail the audio. Wait until nothing has arrived for 4 s.
    let end = Instant::now();
    while state().last_event.is_some_and(|t| t.elapsed() < Duration::from_secs(4)) && end.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(200));
    }
    engine.stop(); // finishes and prints a caption that is still open
    // One lock: two `state()` calls in one statement would deadlock on the first guard.
    let s = state();
    let mut finished = s.finished.clone();
    finished.sort_by_key(|(segment, _)| *segment);
    let result = words(&finished.iter().map(|(_, text)| text.as_str()).collect::<Vec<_>>().join(" "));
    // ponytail: start and end lag only; per-sentence lag needs word times in the reference.
    let lag = audible_span(&samples, rate).map(|(on, off)| {
        let after = |at: Option<Instant>, audio: Duration| at.map(|at| at.saturating_duration_since(start + audio));
        Lag { first_text: after(s.first_text, on), end: after(s.last_final, off) }
    });
    let reference = reference.map(|text| {
        let words = words(&text);
        Reference { errors: edit_distance(&words, &result), words: words.len() }
    });
    let (erased_words, stable_erased_words, segments, errors) = (s.erased_words, s.stable_erased_words, s.finals, s.errors);
    drop(s);
    let session = match (&input.history_dir, input.keep_session) {
        (Some(dir), true) => match history::list(dir, "").map_err(|e| e.to_string())?.first() {
            Some(summary) => Some(history::load(dir, &summary.id).map_err(|e| e.to_string())?),
            None => None,
        },
        _ => None,
    };
    Ok(Score { result, erased_words, stable_erased_words, lag, reference, segments, errors, session, timing: None, feed_offset: start.duration_since(created) })
}

/// Prints the numbers `transcribe` shows after a run.
fn print_score(score: &Score) {
    println!("done: {} segments, {} errors", score.segments, score.errors);
    println!(
        "erasure: {} words shown then replaced ({} of them shown as stable), per {} final words",
        score.erased_words,
        score.stable_erased_words,
        score.result.len()
    );
    let secs = |at: Option<Duration>| at.map_or_else(|| "none".to_owned(), |at| format!("{:.2} s", at.as_secs_f64()));
    if let Some(lag) = score.lag {
        println!("lag: first text {} after speech began; last line finished {} after speech ended", secs(lag.first_text), secs(lag.end));
    }
    if let Some(r) = score.reference {
        println!("word error rate: {:.1}% ({} errors per {} reference words)", 100.0 * r.errors as f64 / r.words.max(1) as f64, r.errors, r.words);
    }
}

/// A clip in a bench folder with the side files that sit beside it.
struct Clip {
    name: String,
    wav: PathBuf,
    reference: Option<PathBuf>,
    subtitle: Option<PathBuf>,
}

/// One bench result: the clip, the provider name, and its score or the reason it failed.
struct Row {
    clip: String,
    provider: String,
    outcome: Result<Score, String>,
}

/// Every `<name>.wav` in the folder with its optional `.txt` and `.srt`/`.vtt` side files, sorted by name.
fn find_clips(dir: &Path) -> Result<Vec<Clip>, String> {
    let entries = std::fs::read_dir(dir).map_err(|e| format!("cannot read {}: {e}", dir.display()))?;
    let mut clips = Vec::new();
    for entry in entries {
        let path = entry.map_err(|e| format!("cannot read {}: {e}", dir.display()))?.path();
        if !path.is_file() || !path.extension().is_some_and(|e| e.eq_ignore_ascii_case("wav")) {
            continue;
        }
        let beside = |ext: &str| Some(path.with_extension(ext)).filter(|p| p.is_file());
        let name = path.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        clips.push(Clip { name, reference: beside("txt"), subtitle: beside("srt").or_else(|| beside("vtt")), wav: path });
    }
    clips.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(clips)
}

/// The requested providers, or every provider with a key. A requested provider without a key is an error.
fn pick_providers(requested: &[Provider], shared: &Shared) -> Result<Vec<Provider>, String> {
    if requested.is_empty() {
        let found: Vec<Provider> = Provider::value_variants().iter().copied().filter(|p| shared.key(*p).0.is_some()).collect();
        return match found.is_empty() {
            true if shared.relay.is_some() => Err("missing DOOT_TOKEN".into()),
            true => Err("no provider key found (set GEMINI_API_KEY, OPENAI_API_KEY or SARVAM_API_KEY)".into()),
            false => Ok(found),
        };
    }
    let mut picked: Vec<Provider> = Vec::new();
    for provider in requested {
        if let (None, name) = shared.key(*provider) {
            return Err(format!("missing {name}"));
        }
        if !picked.iter().any(|p| p.name() == provider.name()) {
            picked.push(*provider);
        }
    }
    Ok(picked)
}

/// Runs every clip on every provider, one after another, and records each outcome. A failed run
/// does not stop the bench. `step` runs one clip on one provider.
// ponytail: sequential and real time, so N runs take the sum of their lengths. Run one task per
// provider at the same time (the services do not share limits) if a bench takes too long.
fn run_bench(clips: &[Clip], providers: &[Provider], mut step: impl FnMut(&Clip, Provider) -> Result<Score, String>) -> Vec<Row> {
    let total = clips.len() * providers.len();
    let mut rows = Vec::with_capacity(total);
    for clip in clips {
        for provider in providers {
            println!("[{}/{total}] {} on {} ...", rows.len() + 1, clip.name, provider.name());
            let outcome = step(clip, *provider);
            match &outcome {
                Ok(score) => println!("  done: {} final words, {} errors", score.result.len(), score.errors),
                Err(message) => println!("  failed: {message}"),
            }
            rows.push(Row { clip: clip.name.clone(), provider: provider.name(), outcome });
        }
    }
    rows
}

/// Checks the clips and subtitle files, prints the plan, runs the bench, then prints (and writes) the table.
fn bench(args: &BenchArgs) -> Result<(), String> {
    let clips = find_clips(&args.dir)?;
    if clips.is_empty() {
        return Err(format!("no .wav files in {}", args.dir.display()));
    }
    let providers = pick_providers(&args.providers, &args.shared)?;
    let mut seconds = 0.0;
    for clip in &clips {
        let reader = hound::WavReader::open(&clip.wav).map_err(|e| format!("cannot open {}: {e}", clip.wav.display()))?;
        seconds += f64::from(reader.duration()) / f64::from(reader.spec().sample_rate.max(1));
        if let Some(subtitle) = &clip.subtitle {
            timing::read_cues(subtitle)?;
        }
    }
    let minutes = seconds / 60.0;
    let names: Vec<String> = providers.iter().map(|p| p.name()).collect();
    println!("bench plan: {} clips, {minutes:.1} min of audio", clips.len());
    println!("providers: {}", names.join(", "));
    println!("minutes sent: {:.1} ({minutes:.1} min x {} providers). Runs go one after another in real time.", minutes * providers.len() as f64, providers.len());
    println!("Provider calls cost money.");
    let mut run_id = 0;
    let rows = run_bench(&clips, &providers, |clip, provider| {
        run_id += 1;
        bench_clip(&args.shared, provider, clip, run_id)
    });
    let table = render_table(&rows);
    println!("\n{table}");
    if let Some(out) = &args.out {
        std::fs::write(out, &table).map_err(|e| format!("cannot write {}: {e}", out.display()))?;
        println!("table written to {}", out.display());
    }
    Ok(())
}

/// The real bench step. With a reference subtitle file it saves the run to a temporary History
/// folder, exports it as SRT and scores its timing, then removes the folder. A run with provider
/// errors and no captions counts as failed.
fn bench_clip(shared: &Shared, provider: Provider, clip: &Clip, run_id: usize) -> Result<Score, String> {
    let dir = clip.subtitle.as_ref().map(|_| std::env::temp_dir().join(format!("doot-bench-{}-{run_id}", std::process::id())));
    let input = ClipInput { wav: &clip.wav, reference: clip.reference.as_deref(), history_dir: dir.clone(), keep_session: dir.is_some() };
    let scored = run_clip(shared, provider, &input, false).and_then(|mut score| {
        if score.errors > 0 && score.segments == 0 {
            return Err(format!("{} provider errors and no captions", score.errors));
        }
        if let Some(subtitle) = &clip.subtitle {
            let exported = score.session.as_ref().map(|s| history::export(s, ExportFormat::Srt)).unwrap_or_default();
            let late = score.feed_offset.as_millis() as u64;
            let shift = |cue: Cue| Cue { start_ms: cue.start_ms.saturating_sub(late), end_ms: cue.end_ms.saturating_sub(late), ..cue };
            let result: Vec<Cue> = timing::parse_cues(&exported)?.into_iter().map(shift).collect();
            score.timing = Some(timing::score(&result, &timing::read_cues(subtitle)?));
        }
        Ok(score)
    });
    if let Some(dir) = dir
        && let Err(e) = std::fs::remove_dir_all(&dir)
        && e.kind() != std::io::ErrorKind::NotFound
    {
        eprintln!("warning: cannot remove {}: {e}", dir.display());
    }
    scored
}

/// A table cell: "-" when there is no value; "|" and line breaks would break the Markdown row.
fn cell(value: Option<String>) -> String {
    value.map_or_else(|| "-".to_owned(), |v| v.replace('|', "/").replace(['\n', '\r'], " "))
}

fn percent(errors: usize, words: usize) -> Option<String> {
    (words > 0).then(|| format!("{:.1}", 100.0 * errors as f64 / words as f64))
}

fn seconds(at: Option<Duration>) -> Option<String> {
    at.map(|at| format!("{:.2} s", at.as_secs_f64()))
}

fn offset_ms(timing: Option<&TimingScore>) -> Option<String> {
    timing.and_then(|t| t.offsets).map(|o| format!("{:.0} ms", o.median_abs_ms))
}

/// A Markdown table: one row per clip and provider, then one summary row per provider with the
/// pooled word error rate (all errors over all reference words), the total erasures and median lags.
/// ponytail: the summary timing is the median of the clips' median offsets, not of all matched words.
fn render_table(rows: &[Row]) -> String {
    let header = ["Clip", "Provider", "Status", "WER %", "Erased / final words", "Stable erased", "First text lag", "End lag", "Timing offset (median abs)"];
    let mut lines = vec![format!("| {} |", header.join(" | ")), format!("|{}", " --- |".repeat(header.len()))];
    let mut add = |cells: [Option<String>; 9]| lines.push(format!("| {} |", cells.map(cell).join(" | ")));
    for row in rows {
        match &row.outcome {
            Ok(s) => add([
                Some(row.clip.clone()),
                Some(row.provider.clone()),
                Some(if s.errors > 0 { format!("ok, {} errors", s.errors) } else { "ok".into() }),
                s.reference.and_then(|r| percent(r.errors, r.words)),
                Some(format!("{}/{}", s.erased_words, s.result.len())),
                Some(s.stable_erased_words.to_string()),
                seconds(s.lag.and_then(|l| l.first_text)),
                seconds(s.lag.and_then(|l| l.end)),
                offset_ms(s.timing.as_ref()),
            ]),
            Err(message) => add([Some(row.clip.clone()), Some(row.provider.clone()), Some(format!("failed: {message}")), None, None, None, None, None, None]),
        }
    }
    let mut names: Vec<&str> = Vec::new();
    for row in rows {
        if !names.contains(&row.provider.as_str()) {
            names.push(&row.provider);
        }
    }
    for name in names {
        let mine: Vec<&Row> = rows.iter().filter(|r| r.provider == name).collect();
        let ok: Vec<&Score> = mine.iter().filter_map(|r| r.outcome.as_ref().ok()).collect();
        let (errors, reference_words) = ok.iter().filter_map(|s| s.reference).fold((0, 0), |(e, w), r| (e + r.errors, w + r.words));
        let (erased, finals) = ok.iter().fold((0, 0), |(e, f), s| (e + s.erased_words, f + s.result.len()));
        let stable_erased: usize = ok.iter().map(|s| s.stable_erased_words).sum();
        let median = |mut values: Vec<f64>| timing::median(&mut values);
        let first = median(ok.iter().filter_map(|s| s.lag?.first_text).map(|d| d.as_secs_f64()).collect());
        let end = median(ok.iter().filter_map(|s| s.lag?.end).map(|d| d.as_secs_f64()).collect());
        let offset = median(ok.iter().filter_map(|s| s.timing.as_ref()?.offsets).map(|o| o.median_abs_ms).collect());
        add([
            Some("ALL CLIPS".into()),
            Some(name.to_owned()),
            Some(format!("{}/{} ok", ok.len(), mine.len())),
            percent(errors, reference_words),
            (!ok.is_empty()).then(|| format!("{erased}/{finals}")),
            (!ok.is_empty()).then(|| stable_erased.to_string()),
            first.map(|v| format!("{v:.2} s")),
            end.map(|v| format!("{v:.2} s")),
            offset.map(|v| format!("{v:.0} ms")),
        ]);
    }
    lines.join("\n") + "\n"
}


/// Clip times of the first and last sample at or above -40 dBFS (the app's audible-onset proxy).
fn audible_span(samples: &[f32], rate: u32) -> Option<(Duration, Duration)> {
    let first = samples.iter().position(|s| s.abs() >= 0.01)?;
    let last = samples.iter().rposition(|s| s.abs() >= 0.01)?;
    let at = |index: usize| Duration::from_secs_f64(index as f64 / f64::from(rate));
    Some((at(first), at(last + 1)))
}

/// Lowercase words; whitespace and punctuation separate words, as in doot-legacy's benchmark.
/// Not "every non-letter": Indic vowel signs and the virama are marks inside a word.
// ponytail: fixed punctuation list instead of Unicode categories; add marks a script needs.
fn words(text: &str) -> Vec<String> {
    let separator = |c: char| c.is_whitespace() || c.is_ascii_punctuation() || "।॥…–—‘’“”«»¿¡、。，！？：；".contains(c);
    text.to_lowercase().split(separator).filter(|w| !w.is_empty()).map(str::to_owned).collect()
}

/// Words of `before` past the part `after` keeps unchanged at its start.
fn erased_suffix(before: &[String], after: &[String]) -> usize {
    before.len() - before.iter().zip(after).take_while(|(a, b)| a == b).count()
}

/// Word-level Levenshtein distance: substitutions + deletions + insertions.
fn edit_distance(reference: &[String], result: &[String]) -> usize {
    let mut row: Vec<usize> = (0..=result.len()).collect();
    for (i, wanted) in reference.iter().enumerate() {
        let mut diagonal = row[0];
        row[0] = i + 1;
        for (j, got) in result.iter().enumerate() {
            let next = (diagonal + usize::from(wanted != got)).min(row[j] + 1).min(row[j + 1] + 1);
            diagonal = row[j + 1];
            row[j + 1] = next;
        }
    }
    row[result.len()]
}

/// Reads a WAV (16/24/32-bit int or 32-bit float) and down-mixes to mono f32.
fn read_wav(path: &Path) -> Result<(Vec<f32>, u32), String> {
    let mut reader = hound::WavReader::open(path).map_err(|e| format!("cannot open {}: {e}", path.display()))?;
    let spec = reader.spec();
    let channels = usize::from(spec.channels.max(1));
    let interleaved: Vec<f32> = match (spec.sample_format, spec.bits_per_sample) {
        (hound::SampleFormat::Float, _) => reader.samples::<f32>().collect::<Result<_, _>>(),
        (hound::SampleFormat::Int, bits) => {
            let scale = 1.0 / (1u64 << (bits - 1)) as f32;
            reader.samples::<i32>().map(|s| s.map(|v| v as f32 * scale)).collect::<Result<_, _>>()
        }
    }
    .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let mono = interleaved.chunks(channels).map(|f| f.iter().sum::<f32>() / channels as f32).collect();
    Ok((mono, spec.sample_rate))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scores_count_word_errors_and_erased_words() {
        let reference = words("The cat sat on the mat.");
        assert_eq!(edit_distance(&reference, &words("the cat sat on the mat")), 0, "case and punctuation do not count");
        assert_eq!(edit_distance(&reference, &words("a cat sat on mat today")), 3, "one substitution, one deletion, one insertion");
        assert_eq!(edit_distance(&reference, &[]), 6);
        assert_eq!(erased_suffix(&words("He shoots, he"), &words("He shoots. He scores")), 0, "growing text erases nothing");
        assert_eq!(erased_suffix(&words("He shoots the bal"), &words("He shoots the ball")), 1);
        let clip = [0.0, 0.0, 0.5, 0.0, -0.2, 0.0];
        assert_eq!(audible_span(&clip, 2), Some((Duration::from_secs(1), Duration::from_millis(2_500))));
        assert_eq!(audible_span(&[0.0; 4], 2), None, "silence has no speech");
        assert_eq!(words("आपका स्वागत है। धन्यवाद"), ["आपका", "स्वागत", "है", "धन्यवाद"], "the virama stays inside its word");
    }

    #[test]
    fn stable_erasure_counts_only_committed_words_that_were_replaced() {
        let mut state = State::default();
        state.show(1, "", "He shoots", false);
        state.show(1, "He shoots", " the bal", false);
        state.show(1, "He shoots", " the ball", false);
        assert_eq!((state.erased_words, state.stable_erased_words), (1, 0), "a replaced tentative word is not a stable erasure");
        state.show(1, "He shot the ball.", "", true);
        assert_eq!((state.erased_words, state.stable_erased_words), (4, 1), "the final replaced the stable word \"shoots\"");
        state.show(2, "", "Hola", false);
        state.show(2, "Hola", "", true);
        assert_eq!(state.stable_erased_words, 1, "each segment keeps its own stable text");
        assert_eq!(state.finished, [(1, "He shot the ball.".to_owned()), (2, "Hola".to_owned())]);
    }

    fn score(reference: Option<(usize, usize)>, erased_words: usize, final_words: usize, first: Option<u64>) -> Score {
        Score {
            result: vec!["w".to_owned(); final_words],
            erased_words,
            stable_erased_words: erased_words / 2,
            lag: Some(Lag { first_text: first.map(Duration::from_millis), end: first.map(|ms| Duration::from_millis(ms * 2)) }),
            reference: reference.map(|(words, errors)| Reference { words, errors }),
            segments: 1,
            errors: 0,
            session: None,
            timing: None,
            feed_offset: Duration::ZERO,
        }
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("doot-cli-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn clips_and_their_side_files_are_found_in_name_order() {
        let dir = temp_dir("clips");
        for name in ["b.wav", "a.wav", "a.txt", "a.vtt", "b.srt", "b.vtt", "orphan.txt", "notes.md"] {
            std::fs::write(dir.join(name), "").unwrap();
        }
        let clips = find_clips(&dir).unwrap();
        let found: Vec<_> = clips.iter().map(|c| (c.name.as_str(), c.reference.is_some(), c.subtitle.as_ref().map(|p| p.extension().unwrap().to_str().unwrap()))).collect();
        assert_eq!(found, [("a", true, Some("vtt")), ("b", false, Some("srt"))], "srt wins over vtt; txt and subtitles are optional");
        assert!(find_clips(&dir.join("missing")).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_bench_loop_runs_every_pair_and_goes_on_after_a_failure() {
        let clip = |name: &str| Clip { name: name.into(), wav: PathBuf::new(), reference: None, subtitle: None };
        let clips = [clip("a"), clip("b")];
        let mut calls = Vec::new();
        let rows = run_bench(&clips, &[Provider::Gemini, Provider::Openai], |clip, provider| {
            calls.push(format!("{}-{}", clip.name, provider.name()));
            if clip.name == "a" && provider.name() == "openai" { Err("did not connect".into()) } else { Ok(score(None, 0, 4, Some(500))) }
        });
        assert_eq!(calls, ["a-gemini", "a-openai", "b-gemini", "b-openai"]);
        assert_eq!(rows.iter().filter(|r| r.outcome.is_err()).count(), 1);
        let table = render_table(&rows);
        assert!(table.contains("| a | openai | failed: did not connect | - | - | - | - | - | - |"), "{table}");
    }

    #[test]
    fn the_summary_pools_errors_over_all_reference_words_and_shows_gaps_as_a_dash() {
        let row = |clip: &str, outcome| Row { clip: clip.into(), provider: "gemini".into(), outcome };
        let rows = [
            row("a", Ok(score(Some((2, 1)), 1, 10, Some(1000)))),
            row("b", Ok(score(Some((10, 1)), 3, 30, Some(3000)))),
            row("c", Ok(score(None, 0, 10, None))),
            row("d", Err("boom | bad".into())),
        ];
        let table = render_table(&rows);
        assert!(table.contains("| a | gemini | ok | 50.0 | 1/10 | 0 | 1.00 s | 2.00 s | - |"), "{table}");
        assert!(table.contains("| b | gemini | ok | 10.0 | 3/30 | 1 | 3.00 s | 6.00 s | - |"), "{table}");
        assert!(table.contains("| c | gemini | ok | - | 0/10 | 0 | - | - | - |"), "no reference and no lag show a dash: {table}");
        assert!(table.contains("failed: boom / bad"), "a pipe would break the row: {table}");
        // Pooled: 2 errors per 12 words = 16.7%, not the mean of 50% and 10%. Erasure 4/50, 1 of them stable. Lags: median of 1 s and 3 s.
        assert!(table.contains("| ALL CLIPS | gemini | 3/4 ok | 16.7 | 4/50 | 1 | 2.00 s | 4.00 s | - |"), "{table}");
    }

    #[test]
    fn providers_come_from_the_keys_and_a_named_one_without_a_key_is_an_error() {
        let shared = |gemini: Option<&str>| Shared { src: "auto".into(), dst: "none".into(), api_key: gemini.map(Into::into), openai_key: Some(String::new()), sarvam_key: None, model: None, chunk_ms: 50, hint: String::new(), glossary: String::new(), relay: None, doot_token: None, text_translate: false };
        let names = |p: Vec<Provider>| p.iter().map(|p| p.name()).collect::<Vec<_>>();
        assert_eq!(names(pick_providers(&[], &shared(Some("k"))).unwrap()), ["gemini"], "an empty key is no key");
        assert!(pick_providers(&[], &shared(None)).is_err());
        assert_eq!(pick_providers(&[Provider::Openai], &shared(Some("k"))).unwrap_err(), "missing OPENAI_API_KEY");
    }

    #[test]
    fn relay_uses_the_doot_token_for_every_provider() {
        let parse = |args: &[&str]| Cli::try_parse_from(["doot-cli", "transcribe", "--wav", "a.wav"].iter().chain(args));
        let Command::Transcribe(args) = parse(&["--relay", "https://api.example.com/", "--provider", "sarvam"]).unwrap().command else { panic!("transcribe") };
        assert_eq!(args.shared.relay.as_deref(), Some("https://api.example.com"), "a trailing slash is trimmed");
        for bad in ["http://api.example.com", "https://api.example.com/?token=x", "api.example.com"] {
            assert!(parse(&["--relay", bad]).is_err(), "{bad}");
        }
        let relayed = |token: Option<&str>| Shared { src: "hi".into(), dst: "none".into(), api_key: Some("gemini-key".into()), openai_key: None, sarvam_key: None, model: None, chunk_ms: 50, hint: String::new(), glossary: String::new(), relay: args.shared.relay.clone(), doot_token: token.map(Into::into), text_translate: false };
        assert_eq!(relayed(Some("tok")).key(Provider::Openai), (Some("tok"), "DOOT_TOKEN"), "the token replaces the provider key");
        assert_eq!(relayed(None).key(Provider::Gemini), (None, "DOOT_TOKEN"));
        assert_eq!(pick_providers(&[], &relayed(None)).unwrap_err(), "missing DOOT_TOKEN");
        assert_eq!(pick_providers(&[Provider::Sarvam], &relayed(Some(""))).unwrap_err(), "missing DOOT_TOKEN", "an empty token is no token");
    }
}
