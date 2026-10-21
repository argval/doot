//! Engine: owns the tokio runtime and wires the pipeline.
//!
//! push_audio -> [audio: resample + VAD gate] -> [asr: WebSocket, reconnect]
//!            -> [stage: stabilizer + translation] -> [dispatcher] -> listener
//!
//! Every hop is bounded. The two audio hops use `DropOldest`, so a slow ASR
//! costs old audio, never memory and never delay on the audio-in path.

use crate::audio::{Chunk, GateEvent, run_audio};
use crate::captions::Captions;
use crate::config::EngineConfig;
use crate::deepgram::DeepgramAsr;
use crate::event::{CaptionEvent, CaptionListener};
use crate::gate::{SileroVad, VadGate};
use crate::openai::OpenAiTranslator;
use crate::queue::DropOldest;
use crate::stabilizer::{SegEvent, Segmenter};
use crate::traits::{AsrCommand, AsrConnection, AsrEvent, AsrProvider, Translator, Vad};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::runtime::Runtime;
use tokio::sync::mpsc;
use tokio::time::{Instant, MissedTickBehavior, interval, sleep, sleep_until};

#[derive(Debug, thiserror::Error)]
pub enum EngineError {
    #[error("cannot start the async runtime: {0}")]
    Runtime(String),
    #[error("cannot start the voice detector: {0}")]
    Vad(String),
    #[error("cannot set up translation: {0}")]
    Translator(String),
}

pub struct Engine {
    ingest: Arc<DropOldest<Chunk>>,
    runtime: Mutex<Option<Runtime>>,
}

impl Engine {
    /// Default providers: Deepgram (ASR), an OpenAI-compatible LLM, Silero (VAD).
    pub fn new(config: EngineConfig, listener: Arc<dyn CaptionListener>) -> Result<Self, EngineError> {
        let asr = DeepgramAsr::new(&config);
        let translator = OpenAiTranslator::new(&config).map_err(|e| EngineError::Translator(e.to_string()))?;
        let vad = SileroVad::new().map_err(|e| EngineError::Vad(e.to_string()))?;
        Self::with_providers(config, listener, asr, translator, vad)
    }

    pub fn with_providers<A, T, V>(
        config: EngineConfig,
        listener: Arc<dyn CaptionListener>,
        asr: A,
        translator: T,
        vad: V,
    ) -> Result<Self, EngineError>
    where
        A: AsrProvider,
        T: Translator,
        V: Vad + 'static,
    {
        let cfg = Arc::new(config);
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("doot-core")
            .enable_all()
            .build()
            .map_err(|e| EngineError::Runtime(e.to_string()))?;

        let ingest = Arc::new(DropOldest::new(256)); // raw push_audio chunks
        let asr_audio = Arc::new(DropOldest::new(256)); // gated 16 kHz frames
        let (gate_tx, gate_rx) = mpsc::channel(32);
        let (asr_event_tx, asr_event_rx) = mpsc::channel(32);
        let (ctl_tx, ctl_rx) = mpsc::channel(8);
        let (out_tx, out_rx) = mpsc::channel(256);

        let gate = VadGate::new(vad, cfg.vad_threshold, cfg.vad_pre_roll_ms, cfg.commit_pause_ms, cfg.vad_hangover_ms);
        let supports_finalize = asr.supports_finalize();

        runtime.spawn(run_audio(ingest.clone(), asr_audio.clone(), gate_tx, gate));
        runtime.spawn(run_asr(Arc::new(asr), asr_audio, ctl_rx, asr_event_tx, out_tx.clone()));
        runtime.spawn(run_stage(cfg, supports_finalize, Arc::new(translator), asr_event_rx, gate_rx, ctl_tx, out_tx));
        runtime.spawn(run_dispatcher(out_rx, listener));

        Ok(Self { ingest, runtime: Mutex::new(Some(runtime)) })
    }

    /// Mono f32 samples at the real device rate. Never blocks, safe from any thread.
    /// Down-mix stereo on the caller side.
    pub fn push_audio(&self, samples: Vec<f32>, sample_rate: u32) {
        self.ingest.push(Chunk { samples, sample_rate });
    }

    /// Stops the pipeline. Blocks up to 2 s for tasks to finish. Do not call
    /// from inside an async runtime.
    pub fn stop(&self) {
        self.ingest.close();
        let runtime = self.runtime.lock().ok().and_then(|mut r| r.take());
        if let Some(rt) = runtime {
            rt.shutdown_timeout(Duration::from_secs(2));
        }
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.stop();
    }
}

// ---------- dispatcher ----------

async fn run_dispatcher(mut rx: mpsc::Receiver<CaptionEvent>, listener: Arc<dyn CaptionListener>) {
    while let Some(event) = rx.recv().await {
        listener.on_event(event);
    }
}

// ---------- ASR task: connect, stream, reconnect with backoff ----------

enum AsrControl {
    Finalize,
}

enum SessionEnd {
    Stopped,
    Lost(Option<String>),
}

async fn run_asr<A: AsrProvider>(
    provider: Arc<A>,
    audio: Arc<DropOldest<Vec<f32>>>,
    mut ctl_rx: mpsc::Receiver<AsrControl>,
    events_tx: mpsc::Sender<AsrEvent>,
    out: mpsc::Sender<CaptionEvent>,
) {
    const MAX_BACKOFF: Duration = Duration::from_secs(30);
    let mut backoff = Duration::from_secs(1);
    let mut first_connect = true;
    loop {
        if audio.is_closed() {
            return;
        }
        match provider.connect().await {
            Err(e) => {
                let _ = out.send(CaptionEvent::Error { message: e.to_string() }).await;
            }
            Ok(conn) => {
                // Audio queued while we reconnect after a loss is stale, drop it.
                // On the first connect it is the start of the speech: keep it.
                if !first_connect {
                    while audio.pop().is_some() {}
                }
                first_connect = false;
                while ctl_rx.try_recv().is_ok() {}
                let _ = out.send(CaptionEvent::Status { message: "ASR connected".into() }).await;
                let started = Instant::now();
                match session(conn, &audio, &mut ctl_rx, &events_tx).await {
                    SessionEnd::Stopped => return,
                    SessionEnd::Lost(reason) => {
                        let why = reason.as_deref().unwrap_or("closed");
                        let _ = out.send(CaptionEvent::Error { message: format!("ASR connection lost ({why}); reconnecting") }).await;
                        if events_tx.send(AsrEvent::Closed(reason)).await.is_err() {
                            return;
                        }
                        if started.elapsed() > Duration::from_secs(10) {
                            backoff = Duration::from_secs(1); // it was healthy for a while
                        }
                    }
                }
            }
        }
        sleep(backoff).await;
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}

/// Pump audio and control messages in, events out, until the session ends.
async fn session(
    conn: AsrConnection,
    audio: &DropOldest<Vec<f32>>,
    ctl_rx: &mut mpsc::Receiver<AsrControl>,
    events_tx: &mpsc::Sender<AsrEvent>,
) -> SessionEnd {
    let AsrConnection { commands, mut events } = conn;
    let mut keepalive = interval(Duration::from_secs(3));
    keepalive.set_missed_tick_behavior(MissedTickBehavior::Delay);
    let mut last_sent = Instant::now();
    let mut ctl_open = true;

    loop {
        tokio::select! {
            ev = events.recv() => match ev {
                None | Some(AsrEvent::Closed(_)) => {
                    return SessionEnd::Lost(match ev { Some(AsrEvent::Closed(r)) => r, _ => None });
                }
                Some(e) => if events_tx.send(e).await.is_err() { return SessionEnd::Stopped },
            },
            frames = audio.recv() => {
                let Some(frames) = frames else { return SessionEnd::Stopped };
                if let Err(end) = send_cmd(&commands, &mut events, events_tx, AsrCommand::Audio(frames)).await { return end }
                last_sent = Instant::now();
            }
            ctl = ctl_rx.recv(), if ctl_open => match ctl {
                Some(AsrControl::Finalize) => {
                    // Send the audio that is still queued first, so the flush covers it.
                    while let Some(frames) = audio.pop() {
                        if let Err(end) = send_cmd(&commands, &mut events, events_tx, AsrCommand::Audio(frames)).await { return end }
                    }
                    if let Err(end) = send_cmd(&commands, &mut events, events_tx, AsrCommand::Finalize).await { return end }
                    last_sent = Instant::now();
                }
                None => ctl_open = false,
            },
            _ = keepalive.tick() => {
                // The ASR closes idle sockets after ~10 s. Best effort, never blocks.
                if last_sent.elapsed() >= Duration::from_secs(3) && commands.try_send(AsrCommand::KeepAlive).is_ok() {
                    last_sent = Instant::now();
                }
            }
        }
    }
}

/// Wait for room in the command channel while still forwarding events, so a
/// full command channel can never deadlock against a full event channel.
async fn send_cmd(
    commands: &mpsc::Sender<AsrCommand>,
    events: &mut mpsc::Receiver<AsrEvent>,
    events_tx: &mpsc::Sender<AsrEvent>,
    cmd: AsrCommand,
) -> Result<(), SessionEnd> {
    let permit = loop {
        tokio::select! {
            p = commands.reserve() => match p {
                Ok(p) => break p,
                Err(_) => return Err(SessionEnd::Lost(None)),
            },
            ev = events.recv() => match ev {
                None => return Err(SessionEnd::Lost(None)),
                Some(AsrEvent::Closed(r)) => return Err(SessionEnd::Lost(r)),
                Some(e) => if events_tx.send(e).await.is_err() { return Err(SessionEnd::Stopped) },
            },
        }
    };
    permit.send(cmd);
    Ok(())
}

// ---------- stage task: segments + translation ----------

struct Stage<T: Translator> {
    seg: Segmenter,
    caps: Captions<T>,
    out: mpsc::Sender<CaptionEvent>,
    speech_start: Instant,
    last_final_at: Option<Instant>,
}

impl<T: Translator> Stage<T> {
    /// Turn segment events into UI events and translation work. The source
    /// event is always sent before the translation stage hears about it, so
    /// SourceFinal always precedes the Final translation.
    async fn apply(&mut self, events: Vec<SegEvent>, now: Instant) -> bool {
        for event in events {
            let sent = match event {
                SegEvent::Opened { id } => {
                    let t0 = self.last_final_at.map_or(self.speech_start, |f| f.max(self.speech_start));
                    self.caps.opened(id, t0, now);
                    true
                }
                SegEvent::Stable { id, words } => {
                    let ok = self.out.send(CaptionEvent::SourcePartial { segment: id, text: words.join(" ") }).await.is_ok();
                    self.caps.stable(id, &words, now);
                    ok
                }
                SegEvent::Final { id, text, .. } => {
                    let ok = self.out.send(CaptionEvent::SourceFinal { segment: id, text: text.clone() }).await.is_ok();
                    self.last_final_at = Some(now);
                    self.caps.source_final(id, text, now);
                    ok
                }
                SegEvent::Dropped { id } => {
                    self.caps.discard(id);
                    true
                }
            };
            if !sent {
                return false;
            }
        }
        self.flush().await
    }

    async fn flush(&mut self) -> bool {
        for event in self.caps.take_events() {
            if self.out.send(event).await.is_err() {
                return false;
            }
        }
        true
    }
}

async fn run_stage<T: Translator>(
    cfg: Arc<EngineConfig>,
    supports_finalize: bool,
    translator: Arc<T>,
    mut asr_rx: mpsc::Receiver<AsrEvent>,
    mut gate_rx: mpsc::Receiver<GateEvent>,
    ctl_tx: mpsc::Sender<AsrControl>,
    out: mpsc::Sender<CaptionEvent>,
) {
    let (caps, mut resp_rx) = Captions::new(cfg.clone(), translator);
    let mut stage = Stage {
        seg: Segmenter::new(cfg.max_segment),
        caps,
        out,
        speech_start: Instant::now(),
        last_final_at: None,
    };
    let mut finalize_deadline: Option<Instant> = None;
    let mut tick = interval(Duration::from_millis(250));
    tick.set_missed_tick_behavior(MissedTickBehavior::Delay);

    loop {
        let caps_deadline = stage.caps.next_deadline();
        let now = Instant::now();
        let alive = tokio::select! {
            ev = asr_rx.recv() => match ev {
                None => return,
                Some(AsrEvent::Partial(text)) => { let e = stage.seg.on_partial(&text, now); stage.apply(e, now).await }
                Some(AsrEvent::Final(text)) => {
                    finalize_deadline = None;
                    let e = stage.seg.on_final(&text, now);
                    stage.apply(e, now).await
                }
                Some(AsrEvent::Closed(_)) => {
                    finalize_deadline = None;
                    let e = stage.seg.on_connection_lost();
                    stage.apply(e, now).await
                }
            },
            gate = gate_rx.recv() => match gate {
                None => return,
                Some(GateEvent::Opened(at)) => { stage.speech_start = at; true }
                Some(GateEvent::Pause) => {
                    if let Some(id) = stage.seg.current_id() {
                        stage.caps.pause(id, now);
                    }
                    stage.flush().await
                }
                Some(GateEvent::Closed) => {
                    if supports_finalize {
                        // Ask the ASR to flush. If it never answers, commit locally.
                        let sent = ctl_tx.try_send(AsrControl::Finalize).is_ok(); // try_send: never block against a busy ASR task
                        tracing::debug!(sent, "gate closed: asked the ASR to finalize");
                        if stage.seg.current_id().is_some() {
                            finalize_deadline = Some(now + cfg.finalize_timeout);
                        }
                        true
                    } else {
                        let e = stage.seg.commit_stable();
                        stage.apply(e, now).await
                    }
                }
            },
            resp = resp_rx.recv() => {
                if let Some(resp) = resp { stage.caps.on_response(resp, now); }
                stage.flush().await
            }
            _ = sleep_until(caps_deadline.unwrap_or(now)), if caps_deadline.is_some() => {
                stage.caps.on_deadline(Instant::now());
                stage.flush().await
            }
            _ = sleep_until(finalize_deadline.unwrap_or(now)), if finalize_deadline.is_some() => {
                finalize_deadline = None;
                let e = stage.seg.commit_stable();
                stage.apply(e, Instant::now()).await
            }
            _ = tick.tick() => { let e = stage.seg.on_tick(now); stage.apply(e, now).await }
        };
        if !alive {
            return;
        }
    }
}
