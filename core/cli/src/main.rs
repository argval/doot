//! doot-cli: runs the full caption pipeline on a WAV file against the real
//! Gemini Live service, at real-time speed, and prints every event with a
//! timestamp. The key comes from `GEMINI_API_KEY` (a repo-root `.env` is loaded).

use clap::{Parser, Subcommand};
use doot_core::{CONNECTED, CaptionEvent, CaptionListener, Engine, EngineConfig, Secret};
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
    #[arg(long, env = "GEMINI_API_KEY", hide_env_values = true)]
    api_key: Option<String>,
    /// Replaces the default Gemini Live model.
    #[arg(long, env = "GEMINI_MODEL")]
    model: Option<String>,
    /// Save the session to this History folder.
    #[arg(long)]
    history_dir: Option<PathBuf>,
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
    finals: usize,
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
                s.finals += 1;
                println!("[{t:7.3}s] SourceFinal   #{segment}  {text}");
            }
            CaptionEvent::Translation { segment, committed, tentative, status, revision } => {
                println!("[{t:7.3}s] Translation   #{segment} r{revision} {status:?}  {committed}{tentative}");
            }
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
    let key = args.api_key.filter(|k| !k.is_empty()).ok_or("missing GEMINI_API_KEY")?;

    let (samples, rate) = read_wav(&args.wav)?;
    let mut config = EngineConfig::new(&args.src, dst, Secret::new(key));
    config.model = args.model;
    config.history_dir = args.history_dir;

    let printer = Arc::new(Printer { start: Instant::now(), state: Mutex::new(State::default()) });
    let state = || printer.state.lock().unwrap_or_else(|e| e.into_inner());
    let engine = Engine::new(config, printer.clone()).map_err(|e| e.to_string())?;
    println!("feeding {:.1}s of audio ({} Hz) in {} ms chunks, real time", samples.len() as f64 / f64::from(rate), rate, args.chunk_ms);

    // Like the app, start feeding audio once the session is up, so the
    // connection time does not eat the first words or distort the latency numbers.
    let connect_wait = Instant::now();
    while !state().connected {
        if state().errors > 0 || connect_wait.elapsed() > Duration::from_secs(15) {
            engine.stop();
            return Err("Gemini did not connect (check GEMINI_API_KEY, the model, and the network)".into());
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
    let (finals, errors) = (state().finals, state().errors);
    println!("done: {finals} segments, {errors} errors");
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
