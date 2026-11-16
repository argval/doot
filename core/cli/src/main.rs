//! doot-cli: runs the full caption pipeline on a WAV file against the real
//! Gemini Live, OpenAI Realtime or Sarvam service, at real-time speed, and prints
//! every event with a timestamp. Provider keys come from a repo-root `.env`.
//! With `--reference` it also scores the result, so changes can be compared.

use clap::{Parser, Subcommand, ValueEnum};
use doot_core::openai::OpenAiRealtime;
use doot_core::sarvam::SarvamRealtime;
use doot_core::{CONNECTED, CaptionEvent, CaptionListener, Engine, EngineConfig, Secret, TranslationStatus};
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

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
}

#[derive(clap::Args)]
struct TranscribeArgs {
    #[arg(long)]
    wav: PathBuf,
    /// Source language code, or "auto".
    #[arg(long, default_value = "auto")]
    src: String,
    /// Target language code, or "none" for transcription only.
    #[arg(long, default_value = "none")]
    dst: String,
    /// The speech service to compare.
    #[arg(long, value_enum, default_value_t = Provider::Gemini)]
    provider: Provider,
    #[arg(long, env = "GEMINI_API_KEY", hide_env_values = true)]
    api_key: Option<String>,
    #[arg(long, env = "OPENAI_API_KEY", hide_env_values = true)]
    openai_key: Option<String>,
    #[arg(long, env = "SARVAM_API_KEY", hide_env_values = true)]
    sarvam_key: Option<String>,
    /// Replaces the provider's default model.
    #[arg(long, env = "GEMINI_MODEL")]
    model: Option<String>,
    /// Save the session to this History folder.
    #[arg(long)]
    history_dir: Option<PathBuf>,
    /// Size of the audio chunks pushed to the engine.
    #[arg(long, default_value_t = 50)]
    chunk_ms: u32,
    /// "What's playing?" hint, such as a show or match name.
    #[arg(long, default_value = "")]
    hint: String,
    /// Names and terms spelled right, comma-separated: "Kylian Mbappé,Vinícius". Gemini and Sarvam only.
    #[arg(long, default_value = "")]
    glossary: String,
    /// Text file with the correct caption text. Prints the word error rate.
    /// For translation, it must be the expected translation, which scores more noisily.
    #[arg(long)]
    reference: Option<PathBuf>,
}

#[derive(Clone, Copy, ValueEnum)]
enum Provider {
    Gemini,
    Openai,
    Sarvam,
}

/// Prints events as they arrive and tracks what the CLI needs to know to stop and to score.
struct Printer {
    start: Instant,
    translating: bool,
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
    /// Words that were shown and then replaced (doot's "erasure").
    erased_words: usize,
}

impl State {
    fn show(&mut self, segment: u64, text: &str, done: bool) {
        let now = Instant::now();
        if !text.is_empty() {
            self.first_text.get_or_insert(now);
        }
        if done {
            self.last_final = Some(now);
        }
        let before = self.shown.insert(segment, text.to_owned()).unwrap_or_default();
        self.erased_words += erased_suffix(&words(&before), &words(text));
        if done {
            self.finished.push((segment, text.to_owned()));
        }
    }
}

impl CaptionListener for Printer {
    fn on_event(&self, event: CaptionEvent) {
        let t = self.start.elapsed().as_secs_f64();
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.last_event = Some(Instant::now());
        match &event {
            CaptionEvent::SourcePartial { segment, committed, tentative } => {
                let text = format!("{committed}{tentative}");
                if !self.translating {
                    s.show(*segment, &text, false);
                }
                println!("[{t:7.3}s] SourcePartial #{segment}  {text}");
            }
            CaptionEvent::SourceFinal { segment, text } => {
                s.finals += 1;
                if !self.translating {
                    s.show(*segment, text, true);
                }
                println!("[{t:7.3}s] SourceFinal   #{segment}  {text}");
            }
            CaptionEvent::Translation { segment, committed, tentative, status, revision } => {
                s.show(*segment, &format!("{committed}{tentative}"), *status == TranslationStatus::Final);
                println!("[{t:7.3}s] Translation   #{segment} r{revision} {status:?}  {committed}{tentative}");
            }
            CaptionEvent::Speaker { segment, speaker } => println!("[{t:7.3}s] Speaker       #{segment}  {speaker}"),
            CaptionEvent::Context { title, names } => println!("[{t:7.3}s] Context       {title}  ({names} names)"),
            CaptionEvent::Status { message } => {
                s.connected |= message == CONNECTED;
                println!("[{t:7.3}s] Status        {message}");
            }
            CaptionEvent::Error { message } => {
                s.errors += 1;
                println!("[{t:7.3}s] ERROR         {message}");
            }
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
    let Command::Transcribe(args) = cli.command;
    let dst = (args.dst != "none").then(|| args.dst.clone());
    let (key, name) = match args.provider {
        Provider::Gemini => (args.api_key, "GEMINI_API_KEY"),
        Provider::Openai => (args.openai_key, "OPENAI_API_KEY"),
        Provider::Sarvam => (args.sarvam_key, "SARVAM_API_KEY"),
    };
    let key = key.filter(|k| !k.is_empty()).ok_or(format!("missing {name}"))?;

    let (samples, rate) = read_wav(&args.wav)?;
    let reference = match &args.reference {
        Some(path) => Some(std::fs::read_to_string(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?),
        None => None,
    };
    let mut config = EngineConfig::new(&args.src, dst, Secret::new(key));
    let translating = config.dst_lang.is_some();
    config.model = args.model;
    config.history_dir = args.history_dir;
    config.context_hint = doot_core::config::normalize_hint(&args.hint);
    config.glossary = doot_core::config::clean_glossary(&args.glossary.split(',').collect::<Vec<_>>());

    let printer = Arc::new(Printer { start: Instant::now(), translating, state: Mutex::new(State::default()) });
    let state = || printer.state.lock().unwrap_or_else(|e| e.into_inner());
    let engine = match args.provider {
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
    println!("feeding {:.1}s of audio ({} Hz) in {} ms chunks, real time", samples.len() as f64 / f64::from(rate), rate, args.chunk_ms);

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
    let chunk = (u64::from(rate) * u64::from(args.chunk_ms) / 1000).max(1) as usize;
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
    println!("done: {} segments, {} errors", s.finals, s.errors);
    let mut finished = s.finished.clone();
    finished.sort_by_key(|(segment, _)| *segment);
    let result = words(&finished.iter().map(|(_, text)| text.as_str()).collect::<Vec<_>>().join(" "));
    println!("erasure: {} words shown then replaced, per {} final words", s.erased_words, result.len());
    // ponytail: start and end lag only; per-sentence lag needs word times in the reference.
    if let Some((on, off)) = audible_span(&samples, rate) {
        let after = |at: Option<Instant>, audio: Duration| at.map_or_else(|| "none".to_owned(), |at| format!("{:.2} s", at.saturating_duration_since(start + audio).as_secs_f64()));
        println!("lag: first text {} after speech began; last line finished {} after speech ended", after(s.first_text, on), after(s.last_final, off));
    }
    if let Some(reference) = reference {
        let reference = words(&reference);
        let errors = edit_distance(&reference, &result);
        println!("word error rate: {:.1}% ({errors} errors per {} reference words)", 100.0 * errors as f64 / reference.len().max(1) as f64, reference.len());
    }
    Ok(())
}

/// Clip times of the first and last sample at or above -40 dBFS (the app's audible-onset proxy).
fn audible_span(samples: &[f32], rate: u32) -> Option<(Duration, Duration)> {
    let first = samples.iter().position(|s| s.abs() >= 0.01)?;
    let last = samples.iter().rposition(|s| s.abs() >= 0.01)?;
    let at = |index: usize| Duration::from_secs_f64(index as f64 / f64::from(rate));
    Some((at(first), at(last + 1)))
}

/// Lowercase words; whitespace and punctuation separate words, as in doot's benchmark.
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
fn read_wav(path: &PathBuf) -> Result<(Vec<f32>, u32), String> {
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
}
