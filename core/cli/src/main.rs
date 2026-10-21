//! doot-cli: runs the full caption pipeline on a WAV file against the real ASR
//! and LLM, at real-time speed, and prints every event with a timestamp.
//! Keys come from environment variables (a repo-root `.env` is loaded).

use clap::{Parser, Subcommand};
use doot_core::{CaptionEvent, CaptionListener, Engine, EngineConfig, Secret, TranslationStatus};
use std::collections::HashSet;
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
    #[arg(long, default_value = "en")]
    src: String,
    /// Target language code, or "none" for transcription only.
    #[arg(long, default_value = "none")]
    dst: String,
    #[arg(long, env = "DEEPGRAM_API_KEY", hide_env_values = true)]
    asr_key: Option<String>,
    #[arg(long, env = "LLM_API_KEY", hide_env_values = true)]
    llm_key: Option<String>,
    #[arg(long, env = "LLM_TENTATIVE_MODEL")]
    tentative_model: Option<String>,
    #[arg(long, env = "LLM_FINAL_MODEL")]
    final_model: Option<String>,
    #[arg(long, env = "LLM_REASONING_EFFORT")]
    reasoning_effort: Option<String>,
    #[arg(long, env = "LLM_BASE_URL")]
    llm_base_url: Option<String>,
    #[arg(long, env = "ASR_MODEL")]
    asr_model: Option<String>,
    /// Turn partial (simultaneous) translation off: only the final pass runs.
    #[arg(long)]
    no_partials: bool,
    #[arg(long, default_value_t = 8)]
    max_segment_secs: u64,
    /// Size of the audio chunks pushed to the engine.
    #[arg(long, default_value_t = 50)]
    chunk_ms: u32,
}

/// Prints events as they arrive and tracks what the CLI needs to know to stop.
struct Printer {
    start: Instant,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    last_event: Option<Instant>,
    source_finals: HashSet<u64>,
    translated: HashSet<u64>,
    errors: usize,
    connected: bool,
}

impl CaptionListener for Printer {
    fn on_event(&self, event: CaptionEvent) {
        let t = self.start.elapsed().as_secs_f64();
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.last_event = Some(Instant::now());
        match &event {
            CaptionEvent::SourcePartial { segment, text } => println!("[{t:7.3}s] SourcePartial #{segment}  {text}"),
            CaptionEvent::SourceFinal { segment, text } => {
                s.source_finals.insert(*segment);
                println!("[{t:7.3}s] SourceFinal   #{segment}  {text}");
            }
            CaptionEvent::Translation { segment, committed, tentative, status, revision } => {
                if *status == TranslationStatus::Final {
                    s.translated.insert(*segment);
                }
                println!("[{t:7.3}s] Translation   #{segment} r{revision} {status:?}  {committed} ⟨{tentative}⟩");
            }
            CaptionEvent::Status { message } => {
                s.connected |= message.contains("ASR connected");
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
        // ONNX Runtime logs a lot at INFO; keep only warnings from it by default.
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "warn,metrics=info,doot_core=info".into()))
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
    let need = |v: Option<String>, what: &str| v.ok_or_else(|| format!("missing {what}"));
    let asr_key = need(args.asr_key, "DEEPGRAM_API_KEY")?;
    let llm_key = if dst.is_some() {
        // Fall back to OPENAI_API_KEY so a plain OpenAI `.env` works.
        need(args.llm_key.or_else(|| std::env::var("OPENAI_API_KEY").ok()), "LLM_API_KEY (or OPENAI_API_KEY)")?
    } else {
        String::new()
    };
    let (tentative, final_model) = if dst.is_some() {
        (need(args.tentative_model, "LLM_TENTATIVE_MODEL / --tentative-model")?, need(args.final_model, "LLM_FINAL_MODEL / --final-model")?)
    } else {
        (String::new(), String::new())
    };

    let (samples, rate) = read_wav(&args.wav)?;
    let mut config = EngineConfig::new(&args.src, dst.clone(), Secret::new(asr_key), Secret::new(llm_key), tentative, final_model);
    config.llm_reasoning_effort = args.reasoning_effort;
    config.translate_partials = !args.no_partials;
    config.max_segment = Duration::from_secs(args.max_segment_secs);
    if let Some(url) = args.llm_base_url {
        config.llm_base_url = url;
    }
    if let Some(model) = args.asr_model {
        config.asr_model = model;
    }

    let printer = Arc::new(Printer { start: Instant::now(), state: Mutex::new(State::default()) });
    let engine = Engine::new(config, printer.clone()).map_err(|e| e.to_string())?;
    println!(
        "feeding {:.1}s of audio ({} Hz) in {} ms chunks, real time",
        samples.len() as f64 / f64::from(rate),
        rate,
        args.chunk_ms
    );

    // Like the app, start feeding audio once the ASR session is up, so the
    // connection time does not eat the first words or distort the latency numbers.
    let connect_wait = Instant::now();
    while !printer.state.lock().unwrap_or_else(|e| e.into_inner()).connected {
        if connect_wait.elapsed() > Duration::from_secs(15) {
            engine.stop();
            return Err("the ASR did not connect within 15 s (check DEEPGRAM_API_KEY and the network)".into());
        }
        std::thread::sleep(Duration::from_millis(50));
    }

    // Real-time pacing against a fixed schedule, so sleep jitter does not accumulate.
    let chunk = (u64::from(rate) * u64::from(args.chunk_ms) / 1000).max(1) as usize;
    let tail = vec![0.0f32; (rate as usize) * 2]; // silence lets the VAD gate close
    let start = Instant::now();
    let mut sent = 0usize;
    for part in samples.chunks(chunk).chain(tail.chunks(chunk)) {
        engine.push_audio(part.to_vec(), rate);
        sent += part.len();
        let due = start + Duration::from_secs_f64(sent as f64 / f64::from(rate));
        std::thread::sleep(due.saturating_duration_since(Instant::now()));
    }

    // Wait until every finished segment has its final translation, or things go quiet.
    let end = Instant::now();
    loop {
        std::thread::sleep(Duration::from_millis(200));
        let s = printer.state.lock().unwrap_or_else(|e| e.into_inner());
        let quiet = s.last_event.is_none_or(|t| t.elapsed() > Duration::from_secs(4));
        let pending = dst.is_some() && s.source_finals.difference(&s.translated).next().is_some();
        if (quiet && !pending) || end.elapsed() > Duration::from_secs(45) {
            if pending {
                eprintln!("warning: gave up waiting for some final translations");
            }
            break;
        }
    }
    let (segments, errors) = {
        let s = printer.state.lock().unwrap_or_else(|e| e.into_inner());
        (s.source_finals.len(), s.errors)
    };
    engine.stop();
    println!("done: {segments} segments, {errors} errors");
    Ok(())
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
