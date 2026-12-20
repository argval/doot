//! Engine: owns the tokio runtime and wires the pipeline.
//!
//! push_audio -> [audio: resample, gate] -> [provider: voice model, reconnect]
//!            -> [dispatcher: captions (segment IDs, History), sound cues, speakers, learned names] -> listener
//!
//! Every hop is bounded. The two audio hops use `DropOldest`, so a slow
//! provider costs old audio, never memory and never delay on the audio-in path.

use crate::audio::{Chunk, SAMPLE_RATE, run_audio};
use crate::captions::Captions;
use crate::cascade::Cascade;
use crate::config::{EngineConfig, Service};
use crate::context::{self, ContextHandle, GeminiText, Learned};
use crate::event::{CaptionEvent, CaptionListener};
use crate::gemini::{FLUSH_CAP, GeminiLive};
use crate::provider::{ProviderConnection, ProviderError, ProviderEvent, SendDelays, SpeechProvider, Timed};
use crate::openai::OpenAiRealtime;
use crate::sarvam::SarvamRealtime;
use crate::queue::DropOldest;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::{Instant, sleep, sleep_until, timeout};

#[derive(Debug, thiserror::Error)]
pub enum EngineError {
    #[error("cannot start the async runtime: {0}")]
    Runtime(String),
}

pub struct Engine {
    ingest: Arc<DropOldest<Chunk>>,
    paused: Arc<AtomicBool>,
    /// The provider's count of 16 kHz samples sent.
    sent: Arc<AtomicU64>,
    send_delays: SendDelays,
    /// Sound cues and speaker turns from the host, with their times.
    notes: mpsc::Sender<HostNote>,
    /// The runtime and the dispatcher task, which ends after the last event.
    runtime: Mutex<Option<(Runtime, JoinHandle<()>)>>,
    /// When `stop` was called. The last name check must end before `stop` stops waiting.
    stopping: Arc<OnceLock<Instant>>,
}

impl Engine {
    /// The provider follows `config.service`: Gemini Live (Translate with a target language,
    /// Transcribe without, or Transcribe then text translation with `text_translation`), Sarvam, or OpenAI Realtime.
    pub fn new(config: EngineConfig, listener: Arc<dyn CaptionListener>) -> Result<Self, EngineError> {
        match config.service {
            Service::Gemini => match config.dst_lang.clone().filter(|_| config.text_translation) {
                Some(target) => {
                    let inner = GeminiLive::new(&EngineConfig { dst_lang: None, ..config.clone() });
                    let model = match &config.relay {
                        Some(base) => GeminiText::via_relay(config.api_key.clone(), base),
                        None => GeminiText::new(config.api_key.clone()),
                    };
                    let prompt = Learned::default().speech_bias(&config.context_hint, &config.glossary);
                    let provider = Cascade::new(inner, model, &config.src_lang, &target, prompt);
                    Self::with_provider(config, listener, provider)
                }
                None => {
                    let provider = GeminiLive::new(&config);
                    Self::with_provider(config, listener, provider)
                }
            },
            Service::Sarvam => {
                let provider = SarvamRealtime::new(&config);
                Self::with_provider(config, listener, provider)
            }
            Service::OpenAi => {
                let provider = OpenAiRealtime::new(&config);
                Self::with_provider(config, listener, provider)
            }
        }
    }

    pub fn with_provider<P: SpeechProvider>(config: EngineConfig, listener: Arc<dyn CaptionListener>, provider: P) -> Result<Self, EngineError> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("doot-core")
            .enable_all()
            .build()
            .map_err(|e| EngineError::Runtime(e.to_string()))?;

        let ingest = Arc::new(DropOldest::new(256)); // raw push_audio chunks
        let audio = Arc::new(DropOldest::new(256)); // 16 kHz chunks
        let (out_tx, out_rx) = mpsc::channel(256);
        let (notes, note_rx) = mpsc::channel(256);
        let paused = Arc::new(AtomicBool::new(false));
        let (closed_tx, closed_rx) = watch::channel(false);
        let sent = provider.sent_samples();
        let send_delays = provider.send_delays();
        let provider = Arc::new(provider);
        let stopping = Arc::new(OnceLock::new());
        let learner = config.context_key.clone().map(|key| {
            let _runtime = runtime.enter();
            let shown_lang = config.dst_lang.as_deref().unwrap_or(&config.src_lang);
            let lookup = if config.name_search { context::Lookup::WithSearch } else { context::Lookup::WithoutSearch };
            let model = match &config.relay {
                Some(base) => GeminiText::via_relay(key, base),
                None => GeminiText::new(key),
            };
            let (handle, learned) = context::spawn_with_deadline(model, &config.context_hint, &config.glossary, shown_lang, context::INFER_TIMEOUT, lookup);
            let current = learned.borrow().clone();
            Learner { handle, learned, current, hint: config.context_hint.clone(), glossary: config.glossary.clone(), stopping: stopping.clone() }
        });

        runtime.spawn(run_audio(ingest.clone(), audio.clone(), config.silence_gate, paused.clone(), closed_tx));
        runtime.spawn(run_provider(provider.clone(), audio, closed_rx, out_tx));
        let dispatcher = runtime.spawn(run_dispatcher(out_rx, note_rx, Captions::new(&config), listener, learner, provider));

        Ok(Self { ingest, paused, sent, send_delays, notes, runtime: Mutex::new(Some((runtime, dispatcher))), stopping })
    }

    /// Mono f32 samples at the real device rate. Never blocks, safe from any thread.
    /// Down-mix stereo on the caller side. Dropped while paused.
    pub fn push_audio(&self, samples: Vec<f32>, sample_rate: u32) {
        self.push_captured_audio(samples, sample_rate, Duration::ZERO);
    }

    /// Preserve the first sample's age across resampling, queuing and reconnection.
    pub fn push_captured_audio(&self, samples: Vec<f32>, sample_rate: u32, age: Duration) {
        if !self.paused.load(Ordering::Relaxed) {
            let now = Instant::now();
            let captured = now.checked_sub(age).unwrap_or(now);
            self.ingest.push(Chunk { captured, samples, sample_rate });
        }
    }

    pub fn send_delays_ms(&self) -> Vec<u64> {
        self.send_delays.snapshot()
    }

    /// On pause the open caption gets its last words and is finished and saved,
    /// as on Stop; then no audio is sent until resume. The engine and its History
    /// session continue. Never blocks; safe to call repeatedly and after `stop`.
    pub fn set_paused(&self, paused: bool) {
        self.paused.store(paused, Ordering::Relaxed);
        if paused {
            // Wakes the audio stage, so the pause takes effect without more audio.
            self.ingest.push(Chunk { captured: Instant::now(), samples: Vec::new(), sample_rate: SAMPLE_RATE });
        }
    }

    /// A sound cue such as "[applause]" at the current audio time. It does not touch
    /// the open caption. Never blocks, safe from any thread; works while paused, gated,
    /// or reconnecting. Ignored after `stop`.
    pub fn add_cue(&self, text: String) {
        if let Err(mpsc::error::TrySendError::Full(_)) = self.notes.try_send(HostNote::Cue(text, Instant::now())) {
            tracing::warn!("dropped a sound cue: the listener is behind");
        }
    }

    /// A span where one speaker talked, from the host's speaker model. `speaker` counts
    /// from 1. The span is given as how long ago it started and ended, because the host
    /// knows it only after the audio. These spans can divide a finished caption.
    /// Never blocks, safe from any thread. Ignored after `stop`.
    pub fn add_speaker(&self, speaker: u8, start_ago_ms: u32, end_ago_ms: u32) {
        let now = Instant::now();
        let at = |ago_ms: u32| now.checked_sub(Duration::from_millis(ago_ms.into())).unwrap_or(now);
        let note = HostNote::Speaker { speaker, start: at(start_ago_ms), end: at(end_ago_ms) };
        if let Err(mpsc::error::TrySendError::Full(_)) = self.notes.try_send(note) {
            tracing::warn!("dropped a speaker turn: the listener is behind");
        }
    }

    /// The host's speaker model has reported every turn up to `covered_ago_ms` ago. Finished
    /// captions that end before that time get their speaker now. Never blocks. Ignored after `stop`.
    pub fn speakers_covered(&self, covered_ago_ms: u32) {
        let now = Instant::now();
        let covered = now.checked_sub(Duration::from_millis(covered_ago_ms.into())).unwrap_or(now);
        if let Err(mpsc::error::TrySendError::Full(_)) = self.notes.try_send(HostNote::Covered(covered)) {
            tracing::warn!("dropped a speaker progress note: the listener is behind");
        }
    }

    /// Seconds of 16 kHz audio sent to the provider since start, across reconnects,
    /// with injected silence and replayed audio: what the service bills.
    pub fn sent_audio_seconds(&self) -> f64 {
        self.sent.load(Ordering::Relaxed) as f64 / f64::from(SAMPLE_RATE)
    }

    /// Stops the pipeline. The open caption gets its last words (up to
    /// `FLUSH_CAP`), then is finished and saved. Time left in `STOP_WAIT` goes to one last name
    /// check. Blocks up to 4 s. Do not call from inside an async runtime.
    pub fn stop(&self) {
        let _ = self.stopping.set(Instant::now());
        self.ingest.close();
        let taken = self.runtime.lock().ok().and_then(|mut r| r.take());
        if let Some((runtime, dispatcher)) = taken {
            let _ = runtime.block_on(async { timeout(STOP_WAIT, dispatcher).await });
            runtime.shutdown_timeout(Duration::from_millis(500));
        }
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.stop();
    }
}

// ---------- dispatcher ----------

/// What the provider task sends on: engine status, or provider output for `Captions`.
#[derive(Debug)]
enum Out {
    Shown(CaptionEvent),
    Connected,
    Provider(ProviderEvent),
}

/// Context learning (see `context`): names are fixed before captions are shown or saved,
/// and each new answer becomes the provider's spelling prompt and corrects the saved lines.
struct Learner {
    handle: ContextHandle,
    learned: watch::Receiver<Learned>,
    /// The answer that new captions are fixed with. It changes only in `update`, together with
    /// the saved lines, so no line is fixed twice with the same name.
    current: Learned,
    hint: String,
    glossary: Vec<String>,
    stopping: Arc<OnceLock<Instant>>,
}

/// Shown once when Google refuses a name search.
const SEARCH_REFUSED: &str = "Google Search was refused (quota or plan), so name lists come from Gemini alone.";

/// The longest wait for the last name check at the end of a session (about one normal call).
const END_CHECK: Duration = Duration::from_millis(2_500);
/// Time kept after the last name check for the History rewrite and the end of the dispatcher.
const END_MARGIN: Duration = Duration::from_millis(250);
/// How long `Engine::stop` waits for the dispatcher: the provider's flush and a margin.
const STOP_WAIT: Duration = FLUSH_CAP.saturating_add(Duration::from_millis(500));

impl Learner {
    /// Takes the newest answer: sends the spelling prompt to the provider, and corrects the
    /// lines that wait for a speaker and the lines saved in History with what changed. Tells
    /// the host the program and name count when they change, and once when search is refused.
    fn update<P: SpeechProvider>(&mut self, captions: &mut Captions, provider: &P) -> Vec<CaptionEvent> {
        let newest = self.learned.borrow_and_update().clone();
        provider.set_prompt(newest.speech_bias(&self.hint, &self.glossary));
        provider.set_terms(newest.keyterms(&self.glossary, crate::sarvam::MAX_KEYTERMS, crate::sarvam::MAX_KEYTERM_CHARS));
        let changes = newest.changes_since(&self.current);
        let mut events = Vec::new();
        let count = |learned: &Learned| learned.names.len() + learned.likely.len();
        if newest.title != self.current.title || count(&newest) != count(&self.current) {
            events.push(CaptionEvent::Context { title: newest.title.clone(), names: u32::try_from(count(&newest)).unwrap_or(u32::MAX) });
        }
        if newest.search_refused && !self.current.search_refused {
            events.push(CaptionEvent::Status { message: SEARCH_REFUSED.into() });
        }
        self.current = newest;
        if !changes.names.is_empty() {
            events.extend(captions.correct(|text| changes.apply(text)));
        }
        events
    }

    /// At the end of a session: one last name check for lines that came after the last one,
    /// then the saved lines are corrected. It ends `END_MARGIN` before `Engine::stop` stops
    /// waiting, and after `END_CHECK` at most; a check that does not answer in time is skipped.
    async fn finish<P: SpeechProvider>(&mut self, captions: &mut Captions, provider: &P) -> Vec<CaptionEvent> {
        let now = Instant::now();
        let left = self.stopping.get().map_or(STOP_WAIT, |at| (*at + STOP_WAIT).saturating_duration_since(now));
        let budget = END_CHECK.min(left.saturating_sub(END_MARGIN));
        if timeout(budget, self.handle.finish()).await.is_err() {
            tracing::debug!("context learning: the last name check did not answer within {} ms", budget.as_millis());
        }
        if self.learned.has_changed().unwrap_or(false) { self.update(captions, provider) } else { Vec::new() }
    }

    /// Fixes learned names in caption text and reports each finished line to the learner.
    fn fix(&self, event: ProviderEvent) -> ProviderEvent {
        let learned = &self.current;
        match event {
            ProviderEvent::Partial { source, translation } => ProviderEvent::Partial { source: learned.apply(&source), translation: learned.apply(&translation) },
            ProviderEvent::TranslationPending { source, start, end } => {
                let source = learned.apply(&source);
                self.handle.note_final(&source, &source);
                ProviderEvent::TranslationPending { source, start, end }
            }
            ProviderEvent::TranslationReady { translation } => ProviderEvent::TranslationReady { translation: learned.apply(&translation) },
            ProviderEvent::Final { source, translation, start, end } => {
                let (source, translation) = (learned.apply(&source), learned.apply(&translation));
                self.handle.note_final(&source, if translation.is_empty() { &source } else { &translation });
                ProviderEvent::Final { source, translation, start, end }
            }
            other => other,
        }
    }
}

/// Waits for a new learned answer; forever when learning is off.
async fn learned_changed(learner: &mut Option<Learner>) -> Result<(), watch::error::RecvError> {
    match learner {
        Some(learner) => learner.learned.changed().await,
        None => std::future::pending().await,
    }
}

/// Turns provider output and sound cues into caption events in one place, so
/// segment IDs reach the listener in order. Ends after the provider task ends.
async fn run_dispatcher<P: SpeechProvider>(
    mut rx: mpsc::Receiver<Out>,
    mut notes: mpsc::Receiver<HostNote>,
    mut captions: Captions,
    listener: Arc<dyn CaptionListener>,
    mut learner: Option<Learner>,
    provider: Arc<P>,
) {
    let note = |captions: &mut Captions, note: HostNote| match note {
        HostNote::Cue(text, at) => captions.cue(&text, captions.ms(at)),
        HostNote::Speaker { speaker, start, end } => {
            captions.add_speaker(speaker, captions.ms(start), captions.ms(end));
            Vec::new()
        }
        HostNote::Covered(at) => captions.speakers_covered(captions.ms(at), captions.ms(Instant::now())),
    };
    loop {
        // A finished caption that waits for its speaker is decided by this time at the latest.
        let deadline = captions.next_deadline();
        let shown = tokio::select! {
            out = rx.recv() => match out {
                Some(Out::Connected) => {
                    let mut fallback = captions.finish_pending();
                    fallback.push(CaptionEvent::Status { message: CONNECTED.into() });
                    fallback
                }
                Some(Out::Shown(event)) => vec![event],
                Some(Out::Provider(event)) => {
                    // The speaker turns that are already here count for a line this event finishes.
                    let mut shown = Vec::new();
                    while let Ok(item) = notes.try_recv() {
                        shown.extend(note(&mut captions, item));
                    }
                    shown.extend(captions.apply(match &learner { Some(learner) => learner.fix(event), None => event }));
                    shown
                }
                None => break,
            },
            Some(item) = notes.recv() => note(&mut captions, item),
            () = sleep_until(deadline.unwrap_or_else(Instant::now)), if deadline.is_some() => {
                captions.settle(captions.ms(Instant::now()))
            }
            Ok(()) = learned_changed(&mut learner) => match &mut learner {
                Some(learner) => learner.update(&mut captions, &*provider),
                None => Vec::new(),
            },
        };
        shown.into_iter().for_each(|event| listener.on_event(event));
    }
    // The last speaker turns come before the open caption is finished, so it can take them.
    // Then every caption that still waits takes the speaker known now, and is saved.
    let mut late = Vec::new();
    while let Ok(item) = notes.try_recv() {
        late.extend(note(&mut captions, item));
    }
    late.extend(captions.finish_pending());
    let open = captions.finish_open();
    let rest = captions.settle_all();
    late.into_iter().chain(open).chain(rest).for_each(|event| listener.on_event(event));
    // Every line is saved now; the last name check can only correct them.
    if let Some(learner) = &mut learner {
        learner.finish(&mut captions, &*provider).await.into_iter().for_each(|event| listener.on_event(event));
    }
}

/// What the host adds beside the audio, with the time it belongs to.
enum HostNote {
    Cue(String, Instant),
    Speaker { speaker: u8, start: Instant, end: Instant },
    /// The speaker model has reported every turn up to this time.
    Covered(Instant),
}

// ---------- provider task: connect, stream, reconnect with backoff ----------

enum SessionEnd {
    Stopped,
    /// The provider asked for a new connection. Not an error.
    Renew,
    Lost(Option<String>),
    /// A problem a new connection cannot fix (`ProviderEvent::Failed`).
    Failed(ProviderError),
}

/// The status message that tells the host a provider session is open.
pub const CONNECTED: &str = "Connected";
/// Audio older than this is not sent: after a reconnect (or when the provider
/// lags) fresh speech matters more than a backlog that delays every later caption.
const MAX_AUDIO_AGE: Duration = Duration::from_secs(2);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// A session this old that asks for a new connection gets it without a wait.
const HEALTHY_SESSION: Duration = Duration::from_secs(10);
/// On Stop, how long the provider gets to finish the open caption: its own flush
/// (up to `FLUSH_CAP`) and a margin, still inside the wait in `Engine::stop`.
const STOP_DRAIN: Duration = FLUSH_CAP.saturating_add(Duration::from_millis(250));

/// Connects, streams, and reconnects with exponential backoff (1 s .. 30 s) on
/// transient failures. A permanent rejection (bad key, bad model) or an account problem,
/// at connect or during a session, emits one event and ends the task (see `give_up`).
/// Returns when the host closes `audio`.
/// While `closed` (paused or gated), a lost session is not reported and is
/// replaced only when audio flows again.
async fn run_provider<P: SpeechProvider>(provider: Arc<P>, audio: Arc<DropOldest<Timed>>, mut closed: watch::Receiver<bool>, out: mpsc::Sender<Out>) {
    const MAX_BACKOFF: Duration = Duration::from_secs(30);
    let mut backoff = Duration::from_secs(1);
    loop {
        if *closed.borrow() {
            tokio::select! {
                open = closed.wait_for(|closed| !closed) => if open.is_err() { return },
                _ = audio.closed() => return,
            }
        }
        let connected = tokio::select! {
            result = timeout(CONNECT_TIMEOUT, provider.connect()) => {
                result.unwrap_or_else(|_| Err(ProviderError::Connect(format!("no answer within {} s", CONNECT_TIMEOUT.as_secs()))))
            }
            _ = audio.closed() => return,
        };
        match connected {
            Err(e @ (ProviderError::Rejected(_) | ProviderError::Account(_))) => return give_up(e, &out).await,
            Err(e) => {
                if !*closed.borrow() {
                    let _ = out.send(Out::Shown(CaptionEvent::Error { message: format!("{e}; retrying in {} s", backoff.as_secs()) })).await;
                }
            }
            Ok(connection) => {
                let _ = out.send(Out::Connected).await;
                let started = Instant::now();
                let end = pump(connection, &audio, &out).await;
                let healthy = started.elapsed() > HEALTHY_SESSION;
                if healthy {
                    backoff = Duration::from_secs(1);
                }
                match end {
                    SessionEnd::Stopped => return,
                    SessionEnd::Failed(e) => return give_up(e, &out).await,
                    _ if *closed.borrow() => continue,
                    SessionEnd::Renew if healthy => continue,
                    SessionEnd::Renew => {}
                    SessionEnd::Lost(reason) => {
                        let why = reason.as_deref().unwrap_or("closed");
                        let _ = out.send(Out::Shown(CaptionEvent::Error { message: format!("Connection lost ({why}); reconnecting") })).await;
                    }
                }
            }
        }
        tokio::select! {
            _ = sleep(backoff) => {}
            _ = audio.closed() => return,
        }
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}

/// Tells the host that captions stopped for good: `Account` for an account problem, else an
/// `Error` that asks the user to fix the setting.
async fn give_up(e: ProviderError, out: &mpsc::Sender<Out>) {
    tracing::error!("{e}");
    let event = match e {
        ProviderError::Account(problem) => CaptionEvent::Account { problem },
        e => CaptionEvent::Error { message: format!("Captions stopped: {e}. Fix the setting and start again.") },
    };
    let _ = out.send(Out::Shown(event)).await;
}

/// Next queued audio that is still fresh, or an end marker of any age. Older audio
/// is dropped and counted.
fn fresh(audio: &DropOldest<Timed>, mut item: Option<Timed>, stale: &mut u64) -> Option<Timed> {
    while let Some((at, samples)) = item {
        if samples.is_empty() || at.elapsed() <= MAX_AUDIO_AGE {
            return Some((at, samples));
        }
        *stale += 1;
        item = audio.pop();
    }
    None
}

/// A provider event is either caption output or the end of its session.
fn route(event: Option<ProviderEvent>) -> Result<ProviderEvent, SessionEnd> {
    match event {
        None => Err(SessionEnd::Lost(None)),
        Some(ProviderEvent::Closed(reason)) => Err(SessionEnd::Lost(reason)),
        Some(ProviderEvent::Reconnect) => Err(SessionEnd::Renew),
        Some(ProviderEvent::Failed(e)) => Err(SessionEnd::Failed(e)),
        Some(event) => Ok(event),
    }
}

async fn emit(event: ProviderEvent, out: &mpsc::Sender<Out>) -> bool {
    out.send(Out::Provider(event)).await.is_ok()
}

/// Pumps audio in and events out until the session ends.
async fn pump(connection: ProviderConnection, audio: &DropOldest<Timed>, out: &mpsc::Sender<Out>) -> SessionEnd {
    let ProviderConnection { audio: tx, mut events } = connection;
    let mut stale = 0;
    let end = 'session: loop {
        tokio::select! {
            event = events.recv() => match route(event) {
                Ok(shown) => if !emit(shown, out).await { break SessionEnd::Stopped },
                Err(end) => break end,
            },
            item = audio.recv() => {
                if item.is_none() { break SessionEnd::Stopped }
                let Some(frame) = fresh(audio, item, &mut stale) else { continue };
                // Wait for room while events still flow, so a full audio channel
                // can never deadlock against a full event channel.
                let permit = loop {
                    tokio::select! {
                        permit = tx.reserve() => break permit,
                        event = events.recv() => match route(event) {
                            Ok(shown) => if !emit(shown, out).await { break 'session SessionEnd::Stopped },
                            Err(end) => break 'session end,
                        },
                    }
                };
                match permit {
                    Ok(permit) => permit.send(frame),
                    // The provider stopped reading audio, so it has ended. Forward what
                    // it sent before that (a last Final may be queued).
                    Err(_) => break loop {
                        match route(events.recv().await) {
                            Ok(shown) => if !emit(shown, out).await { break SessionEnd::Stopped },
                            Err(end) => break end,
                        }
                    },
                }
            }
        }
    };
    if stale > 0 {
        tracing::warn!(stale_chunks = stale, "dropped audio older than {} s", MAX_AUDIO_AGE.as_secs());
    }
    if matches!(end, SessionEnd::Stopped) {
        // The host stopped. Without the audio side the provider finishes the
        // open caption, then closes `events`. A provider stuck in a send never
        // does, so after `STOP_DRAIN` the dispatcher finishes the caption instead.
        drop(tx);
        let drain = async {
            while let Ok(shown) = route(events.recv().await) {
                if !emit(shown, out).await {
                    break;
                }
            }
        };
        if timeout(STOP_DRAIN, drain).await.is_err() {
            tracing::warn!("the provider did not finish within {} ms of Stop", STOP_DRAIN.as_millis());
        }
    }
    end
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Secret;
    use crate::event::TranslationStatus;
    use crate::history;
    use std::collections::VecDeque;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn config() -> EngineConfig {
        EngineConfig::new("es", Some("en".into()), Secret::new("k"))
    }

    /// Test-only provider: each `connect` returns the next scripted outcome.
    struct Script {
        outcomes: Mutex<VecDeque<Result<ProviderConnection, ProviderError>>>,
        connects: AtomicUsize,
    }

    impl SpeechProvider for Script {
        async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
            self.connects.fetch_add(1, Ordering::SeqCst);
            let next = self.outcomes.lock().unwrap().pop_front();
            next.unwrap_or_else(|| Err(ProviderError::Rejected("script ended".into())))
        }
    }

    fn script(outcomes: Vec<Result<ProviderConnection, ProviderError>>) -> Arc<Script> {
        Arc::new(Script { outcomes: Mutex::new(outcomes.into()), connects: AtomicUsize::new(0) })
    }

    fn messages(rx: &mut mpsc::Receiver<Out>) -> Vec<String> {
        std::iter::from_fn(|| rx.try_recv().ok())
            .map(|e| match e {
                Out::Shown(CaptionEvent::Error { message }) => format!("E {message}"),
                Out::Connected => format!("S {CONNECTED}"),
                other => format!("{other:?}"),
            })
            .collect()
    }

    fn done(translation: &str) -> ProviderEvent {
        let now = Instant::now();
        ProviderEvent::Final { source: String::new(), translation: translation.into(), start: now, end: now }
    }

    #[tokio::test]
    async fn relay_account_closes_mid_session_stop_the_engine_without_a_reconnect() {
        use crate::event::AccountProblem;
        use crate::relay::tests::{fake_relay, finish_setup, relay_config};
        use tokio_tungstenite::tungstenite::protocol::{CloseFrame, frame::coding::CloseCode};
        let cases = [
            (Service::Gemini, 4402, AccountProblem::MinutesUsedUp),
            (Service::Sarvam, 4409, AccountProblem::Replaced),
            (Service::OpenAi, 4402, AccountProblem::MinutesUsedUp),
        ];
        for (service, code, problem) in cases {
            let (base, mut sockets) = fake_relay(None).await;
            let config = relay_config(&base, service, Some("en"));
            let (out_tx, mut out_rx) = mpsc::channel(16);
            let task = tokio::spawn(async move {
                let (audio, closed) = (Arc::new(DropOldest::new(8)), watch::channel(false).1);
                match service {
                    Service::Gemini => run_provider(Arc::new(GeminiLive::new(&config)), audio, closed, out_tx).await,
                    Service::Sarvam => run_provider(Arc::new(SarvamRealtime::new(&config)), audio, closed, out_tx).await,
                    Service::OpenAi => run_provider(Arc::new(OpenAiRealtime::new(&config)), audio, closed, out_tx).await,
                }
            });
            let (_, mut server) = sockets.recv().await.unwrap();
            finish_setup(service, &mut server).await;
            server.close(Some(CloseFrame { code: CloseCode::from(code), reason: "x".into() })).await.unwrap();
            timeout(Duration::from_secs(5), task).await.expect("the provider task ends").unwrap();
            let shown: Vec<Out> = std::iter::from_fn(|| out_rx.try_recv().ok()).collect();
            assert!(matches!(shown.as_slice(), [Out::Connected, Out::Shown(CaptionEvent::Account { problem: p })] if *p == problem), "{service:?}: {shown:?}");
            assert!(sockets.try_recv().is_err(), "{service:?}: no reconnect");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn transient_failure_retries_and_permanent_rejection_stops() {
        let p = script(vec![Err(ProviderError::Connect("dns".into())), Err(ProviderError::Rejected("1008 API key not valid".into()))]);
        let (out_tx, mut out_rx) = mpsc::channel(8);
        let t = Instant::now();
        run_provider(p.clone(), Arc::new(DropOldest::new(8)), watch::channel(false).1, out_tx).await; // returns: no endless retry
        assert_eq!(p.connects.load(Ordering::SeqCst), 2);
        assert_eq!(t.elapsed(), Duration::from_secs(1), "one backoff step between the attempts");
        let m = messages(&mut out_rx);
        assert_eq!(m.len(), 2, "{m:?}");
        assert!(m[0].contains("dns; retrying in 1 s"), "{m:?}");
        assert!(m[1].contains("API key not valid") && m[1].contains("Captions stopped"), "{m:?}");
    }

    #[tokio::test(start_paused = true)]
    async fn hung_connect_times_out_and_stop_ends_the_wait() {
        struct Hang;
        impl SpeechProvider for Hang {
            async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
                std::future::pending().await
            }
        }
        let audio = Arc::new(DropOldest::new(8));
        let (out_tx, mut out_rx) = mpsc::channel(8);
        let task = tokio::spawn(run_provider(Arc::new(Hang), audio.clone(), watch::channel(false).1, out_tx));
        tokio::time::sleep(CONNECT_TIMEOUT + Duration::from_millis(1)).await;
        assert!(messages(&mut out_rx)[0].contains("no answer within 10 s"));
        audio.close();
        timeout(Duration::from_millis(1), task).await.expect("a stop does not wait for the backoff or the connect").unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_renewed_session_reconnects_without_an_error() {
        let (first_audio, _first_rx) = mpsc::channel(8);
        let (first_tx, first_events) = mpsc::channel(8);
        let (second_audio, _second_rx) = mpsc::channel(8);
        let (second_tx, second_events) = mpsc::channel(8);
        let p = script(vec![
            Ok(ProviderConnection { audio: first_audio, events: first_events }),
            Ok(ProviderConnection { audio: second_audio, events: second_events }),
        ]);
        let audio = Arc::new(DropOldest::new(8));
        let (out_tx, mut out_rx) = mpsc::channel(8);
        let task = tokio::spawn(run_provider(p.clone(), audio.clone(), watch::channel(false).1, out_tx));
        tokio::time::sleep(HEALTHY_SESSION + Duration::from_secs(1)).await;
        first_tx.send(ProviderEvent::Reconnect).await.unwrap();
        second_tx.send(done("after")).await.unwrap();
        tokio::time::sleep(Duration::from_millis(1)).await;
        assert_eq!(p.connects.load(Ordering::SeqCst), 2, "no backoff before the second connection");
        let m = messages(&mut out_rx);
        assert_eq!(m.iter().filter(|m| m.starts_with('E')).count(), 0, "{m:?}");
        assert_eq!(m.iter().filter(|m| *m == "S Connected").count(), 2, "{m:?}");
        audio.close();
        drop(second_tx);
        task.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn a_session_lost_while_closed_is_replaced_quietly_when_audio_flows() {
        let (first_audio, _first_rx) = mpsc::channel(8);
        let (first_tx, first_events) = mpsc::channel(8);
        let (second_audio, _second_rx) = mpsc::channel(8);
        let (second_tx, second_events) = mpsc::channel(8);
        let p = script(vec![
            Ok(ProviderConnection { audio: first_audio, events: first_events }),
            Ok(ProviderConnection { audio: second_audio, events: second_events }),
        ]);
        let audio = Arc::new(DropOldest::new(8));
        let (closed_tx, closed_rx) = watch::channel(false);
        let (out_tx, mut out_rx) = mpsc::channel(8);
        let task = tokio::spawn(run_provider(p.clone(), audio.clone(), closed_rx, out_tx));
        tokio::time::sleep(Duration::from_millis(1)).await;
        closed_tx.send_replace(true);
        first_tx.send(ProviderEvent::Closed(Some("1000 idle".into()))).await.unwrap();
        tokio::time::sleep(Duration::from_secs(60)).await;
        assert_eq!(p.connects.load(Ordering::SeqCst), 1, "no connection while no audio flows");
        closed_tx.send_replace(false);
        tokio::time::sleep(Duration::from_millis(1)).await;
        assert_eq!(p.connects.load(Ordering::SeqCst), 2, "audio flows again: connect at once");
        let m = messages(&mut out_rx);
        assert_eq!(m, ["S Connected", "S Connected"], "no error and no notice");
        audio.close();
        drop(second_tx);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn events_queued_before_a_close_are_not_lost() {
        // The provider already ended: a Final and Closed are queued, its audio side is gone.
        let (tx, audio_rx) = mpsc::channel(1);
        drop(audio_rx);
        let (event_tx, events) = mpsc::channel(8);
        event_tx.send(done("last words")).await.unwrap();
        event_tx.send(ProviderEvent::Closed(Some("1011 overloaded".into()))).await.unwrap();
        drop(event_tx);
        let audio = DropOldest::new(8);
        audio.push((Instant::now(), vec![0.0; 512])); // makes the audio branch race the event branch
        let (out_tx, mut out_rx) = mpsc::channel(8);
        let end = pump(ProviderConnection { audio: tx, events }, &audio, &out_tx).await;
        assert!(matches!(end, SessionEnd::Lost(Some(ref r)) if r == "1011 overloaded"));
        assert!(matches!(out_rx.try_recv(), Ok(Out::Provider(ProviderEvent::Final { translation, .. })) if translation == "last words"));
    }

    #[tokio::test(start_paused = true)]
    async fn stop_gives_up_on_a_provider_stuck_in_a_send() {
        // The provider never reads its audio and never closes its events, as when a send hangs.
        let (tx, _audio_rx) = mpsc::channel(1);
        let (_event_tx, events) = mpsc::channel::<ProviderEvent>(8);
        let audio = DropOldest::new(8);
        audio.close();
        let (out_tx, _out_rx) = mpsc::channel(8);
        let t = Instant::now();
        let end = timeout(Duration::from_secs(60), pump(ProviderConnection { audio: tx, events }, &audio, &out_tx)).await;
        assert!(matches!(end, Ok(SessionEnd::Stopped)), "the pump waits for a stuck provider forever");
        assert!(t.elapsed() > FLUSH_CAP, "the provider gets its full flush time");
        assert!(t.elapsed() < FLUSH_CAP + Duration::from_millis(500), "the dispatcher still has time before Engine::stop gives up");
    }

    #[tokio::test]
    async fn reconnect_cannot_assign_a_translation_to_the_previous_connection() {
        let (tx, rx) = mpsc::channel(8);
        let (_notes, notes) = mpsc::channel(1);
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let pending = |text: &str| Out::Provider(ProviderEvent::TranslationPending {
            source: text.into(), start: Instant::now(), end: Instant::now(),
        });
        tx.send(pending("¿Cómo?")).await.unwrap();
        tx.send(Out::Connected).await.unwrap();
        tx.send(pending("Bien.")).await.unwrap();
        tx.send(Out::Provider(ProviderEvent::TranslationReady { translation: "Fine.".into() })).await.unwrap();
        drop(tx);
        run_dispatcher(rx, notes, Captions::new(&config()), collected.clone(), None, Arc::new(Prompts::default())).await;
        let events = collected.0.lock().unwrap();
        let translations: Vec<_> = events.iter().filter_map(|e| match e {
            CaptionEvent::Translation { segment, status, committed, .. } => Some((*segment, *status, committed.as_str())),
            _ => None,
        }).collect();
        assert_eq!(translations, [(1, TranslationStatus::Unavailable, ""), (2, TranslationStatus::Final, "Fine.")]);
    }

    #[tokio::test]
    async fn a_caption_left_open_when_the_provider_ends_is_finished_and_saved() {
        let dir = std::env::temp_dir().join(format!("doot-engine-open-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut config = config();
        config.history_dir = Some(dir.clone());
        let (tx, rx) = mpsc::channel(8);
        let (_cue_tx, cue_rx) = mpsc::channel(1);
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let task = tokio::spawn(run_dispatcher(rx, cue_rx, Captions::new(&config), collected.clone(), None, Arc::new(Prompts::default())));
        tx.send(Out::Provider(ProviderEvent::Partial { source: "Hola".into(), translation: "Hello".into() })).await.unwrap();
        drop(tx); // the provider ended without a Final
        task.await.unwrap();

        let events = collected.0.lock().unwrap().clone();
        assert!(matches!(events.last(), Some(CaptionEvent::Translation { segment: 1, committed, status: TranslationStatus::Final, revision: 2, .. }) if committed == "Hello"), "{events:?}");
        let sessions = history::list(&dir, "").unwrap();
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].preview, "Hello");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test(start_paused = true)]
    async fn a_finished_line_gets_its_speaker_when_the_model_catches_up_or_at_the_deadline() {
        let mut config = config();
        config.speaker_labels = true;
        let (tx, rx) = mpsc::channel(8);
        let (note_tx, note_rx) = mpsc::channel(8);
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let task = tokio::spawn(run_dispatcher(rx, note_rx, Captions::new(&config), collected.clone(), None, Arc::new(Prompts::default())));
        let speakers = || -> Vec<CaptionEvent> {
            collected.0.lock().unwrap().iter().filter(|e| matches!(e, CaptionEvent::Speaker { .. })).cloned().collect()
        };
        let start = Instant::now();
        let end = start + Duration::from_secs(1);
        tx.send(Out::Provider(ProviderEvent::Final { source: "Hola.".into(), translation: "Hello.".into(), start, end })).await.unwrap();
        note_tx.send(HostNote::Speaker { speaker: 2, start, end }).await.ok().unwrap();
        sleep(Duration::from_millis(10)).await;
        assert!(speakers().is_empty(), "the model has not covered the line yet");
        note_tx.send(HostNote::Covered(end)).await.ok().unwrap();
        sleep(Duration::from_millis(10)).await;
        assert_eq!(speakers(), vec![CaptionEvent::Speaker { segment: 1, speaker: 2 }], "a late label for a shown line");

        // Start after the first voice ends. Simultaneous voices produce an overlap label.
        sleep(Duration::from_secs(1)).await;
        // No progress at all: the timer decides the line `SPEAKER_WAIT_MS` after its audio.
        let (start, end) = (Instant::now(), Instant::now() + Duration::from_secs(1));
        note_tx.send(HostNote::Speaker { speaker: 1, start, end }).await.ok().unwrap();
        tx.send(Out::Provider(ProviderEvent::Final { source: "Adiós.".into(), translation: "Bye.".into(), start, end })).await.unwrap();
        sleep(Duration::from_millis(1_000 + crate::captions::SPEAKER_WAIT_MS - 100)).await;
        assert_eq!(speakers().len(), 1);
        sleep(Duration::from_millis(200)).await;
        assert_eq!(speakers().last(), Some(&CaptionEvent::Speaker { segment: 2, speaker: 1 }));
        drop(tx);
        task.await.unwrap();
    }

    #[tokio::test(start_paused = true)]
    async fn audio_older_than_the_limit_is_skipped() {
        let (tx, mut audio_rx) = mpsc::channel(8);
        let (event_tx, events) = mpsc::channel(8);
        let audio = Arc::new(DropOldest::new(8));
        audio.push((Instant::now(), vec![1.0])); // queued while the connection was down
        tokio::time::advance(MAX_AUDIO_AGE + Duration::from_millis(1)).await;
        audio.push((Instant::now(), vec![2.0]));
        audio.close();
        let (out_tx, _out_rx) = mpsc::channel(8);
        let pumping = tokio::spawn(async move { pump(ProviderConnection { audio: tx, events }, &audio, &out_tx).await });
        assert!(matches!(audio_rx.recv().await, Some((_, samples)) if samples == vec![2.0]), "only fresh audio is sent");
        assert!(audio_rx.recv().await.is_none(), "a stop closes the audio side");
        drop(event_tx); // the provider ends after its audio side closes
        assert!(matches!(pumping.await.unwrap(), SessionEnd::Stopped));
    }

    /// Test-only provider: audio opens a caption; an end marker or the end of audio
    /// finishes it. Counts the audio frames it gets.
    #[derive(Default)]
    struct Echo(Arc<AtomicUsize>);

    impl SpeechProvider for Echo {
        async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
            let (audio, mut audio_rx) = mpsc::channel::<Timed>(8);
            let (event_tx, events) = mpsc::channel(8);
            let frames = self.0.clone();
            tokio::spawn(async move {
                let mut open = false;
                while let Some((_, samples)) = audio_rx.recv().await {
                    if samples.is_empty() {
                        if std::mem::take(&mut open) {
                            let _ = event_tx.send(done("Hello.")).await;
                        }
                        continue;
                    }
                    frames.fetch_add(1, Ordering::SeqCst);
                    if !open {
                        open = true;
                        let _ = event_tx.send(ProviderEvent::Partial { source: "Hola".into(), translation: "Hello".into() }).await;
                    }
                }
                if open {
                    let _ = event_tx.send(done("Hello.")).await;
                }
            });
            Ok(ProviderConnection { audio, events })
        }
    }

    struct Collect(Mutex<Vec<CaptionEvent>>);

    impl CaptionListener for Collect {
        fn on_event(&self, event: CaptionEvent) {
            self.0.lock().unwrap().push(event);
        }
    }

    /// Test-only provider that never connects and records the spelling prompts it gets.
    #[derive(Default)]
    struct Prompts(Mutex<Vec<String>>);

    impl SpeechProvider for Prompts {
        async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
            std::future::pending().await
        }
        fn set_prompt(&self, prompt: String) {
            self.0.lock().unwrap().push(prompt);
        }
    }

    /// Test-only text model that never answers: the test sets what was learned itself.
    struct Silent;

    impl context::TextModel for Silent {
        async fn generate(&self, _system: &str, _prompt: &str, _search: bool) -> Result<String, context::TextError> {
            std::future::pending().await
        }
    }

    fn learner(handle: ContextHandle, learned: watch::Receiver<Learned>, hint: &str, glossary: &[&str]) -> Learner {
        let glossary = glossary.iter().map(|term| (*term).to_owned()).collect();
        Learner { handle, learned, current: Learned::default(), hint: hint.into(), glossary, stopping: Arc::default() }
    }

    fn mbappe() -> Learned {
        Learned { names: vec![context::LearnedName { heard: "embappe".into(), canonical: "Mbappé".into(), spoken: Some("Mbappé".into()) }], ..Learned::default() }
    }

    fn temp_history(name: &str) -> (EngineConfig, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("doot-engine-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        (EngineConfig { history_dir: Some(dir.clone()), ..config() }, dir)
    }

    fn saved(dir: &std::path::Path) -> history::HistorySession {
        history::load(dir, &history::list(dir, "").unwrap()[0].id).unwrap()
    }

    #[tokio::test]
    async fn learned_names_fix_captions_and_reach_the_provider_prompt() {
        let (learned_tx, learned) = watch::channel(Learned::default());
        let (handle, _) = context::spawn(Silent, "", &[], "en");
        let learner = learner(handle, learned, "Copa del Rey", &["Vinícius Júnior"]);
        let provider = Arc::new(Prompts::default());
        let (tx, rx) = mpsc::channel(8);
        let (_cue_tx, cue_rx) = mpsc::channel(1);
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let task = tokio::spawn(run_dispatcher(rx, cue_rx, Captions::new(&config()), collected.clone(), Some(learner), provider.clone()));

        let name = context::LearnedName { heard: "embappe".into(), canonical: "Mbappé".into(), spoken: Some("Mbappé".into()) };
        learned_tx.send_replace(Learned { title: "Copa del Rey".into(), names: vec![name], ..Learned::default() });
        tokio::time::sleep(Duration::from_millis(20)).await;
        tx.send(Out::Provider(done("Goal by Embappe."))).await.unwrap();
        drop(tx);
        task.await.unwrap();

        let events = collected.0.lock().unwrap().clone();
        assert!(events.iter().any(|e| matches!(e, CaptionEvent::Translation { committed, .. } if committed == "Goal by Mbappé.")), "{events:?}");
        let prompts = provider.0.lock().unwrap().clone();
        assert_eq!(prompts, ["The listener is watching or listening to: Copa del Rey. Known names and terms: Vinícius Júnior. Names heard so far: Mbappé. Prefer these spellings."]);
    }

    #[tokio::test(start_paused = true)]
    async fn new_names_correct_saved_and_waiting_lines_but_keep_everything_else() {
        let (mut config, dir) = temp_history("correct");
        config.speaker_labels = true;
        let (learned_tx, learned) = watch::channel(Learned::default());
        let (handle, _) = context::spawn(Silent, "", &[], "en");
        let (tx, rx) = mpsc::channel(8);
        let (note_tx, note_rx) = mpsc::channel(8);
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let task = tokio::spawn(run_dispatcher(rx, note_rx, Captions::new(&config), collected.clone(), Some(learner(handle, learned, "", &[])), Arc::new(Prompts::default())));
        let final_line = |source: &str, translation: &str, start: Instant| {
            Out::Provider(ProviderEvent::Final { source: source.into(), translation: translation.into(), start, end: start + Duration::from_secs(1) })
        };

        let start = Instant::now();
        tx.send(final_line("Gol de Embappe.", "Goal by Embappe.", start)).await.unwrap();
        note_tx.send(HostNote::Speaker { speaker: 2, start, end: start + Duration::from_secs(1) }).await.ok().unwrap();
        note_tx.send(HostNote::Covered(start + Duration::from_secs(1))).await.ok().unwrap();
        sleep(Duration::from_millis(10)).await;
        history::rename(&dir, &history::list(&dir, "").unwrap()[0].id, "Match").unwrap();
        tx.send(final_line("Embappe otra vez.", "Embappe again.", Instant::now())).await.unwrap();
        sleep(Duration::from_millis(10)).await;
        let before = saved(&dir);
        let shown = collected.0.lock().unwrap().len();

        learned_tx.send_replace(mbappe());
        sleep(Duration::from_millis(10)).await;
        let events = collected.0.lock().unwrap()[shown..].to_vec();
        assert_eq!(events, vec![CaptionEvent::Context { title: String::new(), names: 1 }], "the overlay is not told about a finished line, only the name count");
        let after = saved(&dir);
        assert_eq!(after.summary.title, "Match");
        assert_eq!((after.segments[0].source.as_str(), after.segments[0].text.as_str()), ("Gol de Mbappé.", "Goal by Mbappé."));
        let keep = |s: &history::HistorySegment| (s.start_ms, s.end_ms, s.speaker);
        assert_eq!(after.segments.iter().map(keep).collect::<Vec<_>>(), before.segments.iter().map(keep).collect::<Vec<_>>());

        drop(tx);
        task.await.unwrap();
        let end = saved(&dir);
        assert_eq!((end.segments.len(), end.segments[1].source.as_str(), end.segments[1].text.as_str()), (2, "Mbappé otra vez.", "Mbappé again."), "the waiting line was corrected too");
        assert_eq!(end.segments[0].speaker, Some(2));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test(start_paused = true)]
    async fn the_last_name_check_corrects_the_last_lines_after_they_are_saved() {
        let (config, dir) = temp_history("last-check");
        let fake = context::tests::Fake { delay: Duration::from_secs(1), ..context::tests::Fake::replying(vec![Ok(context::tests::MBAPPE.into())]) };
        let (handle, learned) = context::spawn(fake.clone(), "", &[], "en");
        let (tx, rx) = mpsc::channel(8);
        let (_note_tx, note_rx) = mpsc::channel(1);
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let task = tokio::spawn(run_dispatcher(rx, note_rx, Captions::new(&config), collected.clone(), Some(learner(handle, learned, "", &[])), Arc::new(Prompts::default())));
        tx.send(Out::Provider(done("Goal by Embappe."))).await.unwrap();
        sleep(Duration::from_millis(10)).await;
        assert_eq!(fake.calls(), 0, "one short line starts no normal call");
        drop(tx);
        task.await.unwrap();
        assert_eq!(fake.calls(), 1);
        assert_eq!(saved(&dir).segments[0].text, "Goal by Mbappé.");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test(start_paused = true)]
    async fn the_last_name_check_keeps_to_its_budget_and_needs_learning() {
        for (stopped_ago, budget) in [(None, END_CHECK), (Some(Duration::from_secs(3)), STOP_WAIT - Duration::from_secs(3) - END_MARGIN)] {
            let (config, dir) = temp_history("budget");
            let fake = context::tests::Fake { delay: Duration::from_secs(10), ..context::tests::Fake::default() };
            let (handle, learned) = context::spawn(fake.clone(), "", &[], "en");
            let learner = learner(handle, learned, "", &[]);
            let stopping = learner.stopping.clone();
            let (tx, rx) = mpsc::channel(8);
            let (_note_tx, note_rx) = mpsc::channel(1);
            let task = tokio::spawn(run_dispatcher(rx, note_rx, Captions::new(&config), Arc::new(Collect(Mutex::new(Vec::new()))), Some(learner), Arc::new(Prompts::default())));
            tx.send(Out::Provider(done("Goal by Embappe."))).await.unwrap();
            sleep(Duration::from_millis(10)).await;
            let start = Instant::now();
            if let Some(ago) = stopped_ago {
                stopping.set(start - ago).unwrap();
            }
            drop(tx);
            task.await.unwrap();
            assert_eq!(start.elapsed(), budget, "stopped {stopped_ago:?} ago");
            assert_eq!(fake.calls(), 1);
            assert_eq!(saved(&dir).segments[0].text, "Goal by Embappe.", "a slow check is skipped; the line is saved");
            let _ = std::fs::remove_dir_all(&dir);
        }

        let (tx, rx) = mpsc::channel(8);
        let (_note_tx, note_rx) = mpsc::channel(1);
        let task = tokio::spawn(run_dispatcher(rx, note_rx, Captions::new(&config()), Arc::new(Collect(Mutex::new(Vec::new()))), None, Arc::new(Prompts::default())));
        tx.send(Out::Provider(done("Goal by Embappe."))).await.unwrap();
        let start = Instant::now();
        drop(tx);
        task.await.unwrap();
        assert_eq!(start.elapsed(), Duration::ZERO, "learning off: no check");
    }

    #[test]
    fn stop_finishes_the_open_caption_and_saves_it() {
        let dir = std::env::temp_dir().join(format!("doot-engine-stop-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut config = config();
        config.history_dir = Some(dir.clone());
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let engine = Engine::with_provider(config, collected.clone(), Echo::default()).unwrap();

        let waited = std::time::Instant::now();
        while !collected.0.lock().unwrap().iter().any(|e| matches!(e, CaptionEvent::Translation { .. })) {
            assert!(waited.elapsed() < Duration::from_secs(5), "no caption: {:?}", collected.0.lock().unwrap());
            engine.push_audio(vec![0.1; 800], 16_000);
            std::thread::sleep(Duration::from_millis(10));
        }
        engine.stop();

        let events = collected.0.lock().unwrap().clone();
        assert_eq!(events.first(), Some(&CaptionEvent::Status { message: CONNECTED.into() }));
        let last = events.last().unwrap();
        assert!(matches!(last, CaptionEvent::Translation { segment: 1, committed, status: TranslationStatus::Final, revision: 2, .. } if committed == "Hello."), "{events:?}");
        let sessions = history::list(&dir, "").unwrap();
        assert_eq!(sessions.len(), 1);
        assert_eq!((sessions[0].preview.as_str(), sessions[0].src_lang.as_str(), sessions[0].dst_lang.as_deref()), ("Hello.", "es", Some("en")));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_cue_while_paused_gets_its_own_segment_beside_the_open_caption() {
        let dir = std::env::temp_dir().join(format!("doot-engine-cue-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut config = config();
        config.history_dir = Some(dir.clone());
        let (audio, _audio_rx) = mpsc::channel(8);
        let (event_tx, events) = mpsc::channel(8);
        let provider = Script { outcomes: Mutex::new(VecDeque::from([Ok(ProviderConnection { audio, events })])), connects: AtomicUsize::new(0) };
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let engine = Engine::with_provider(config, collected.clone(), provider).unwrap();
        let wait_for = |count: usize| {
            let waited = std::time::Instant::now();
            while collected.0.lock().unwrap().len() < count {
                assert!(waited.elapsed() < Duration::from_secs(5), "timed out: {:?}", collected.0.lock().unwrap());
                std::thread::sleep(Duration::from_millis(5));
            }
        };

        event_tx.blocking_send(ProviderEvent::Partial { source: "Hola".into(), translation: "Hello".into() }).unwrap();
        wait_for(3);
        engine.set_paused(true);
        engine.add_cue(" [applause] ".into());
        wait_for(5);
        event_tx.blocking_send(done("Hello.")).unwrap();
        wait_for(7);
        drop(event_tx);
        engine.stop();
        engine.add_cue("[late]".into()); // after stop: ignored

        use TranslationStatus::{Final, Tentative};
        let t = |segment, text: &str, status, revision| {
            let (committed, tentative) = if status == Final { (text.into(), String::new()) } else { (String::new(), text.into()) };
            CaptionEvent::Translation { segment, committed, tentative, status, revision }
        };
        assert_eq!(
            *collected.0.lock().unwrap(),
            vec![
                CaptionEvent::Status { message: CONNECTED.into() },
                CaptionEvent::SourcePartial { segment: 1, committed: String::new(), tentative: "Hola".into() },
                t(1, "Hello", Tentative, 1),
                CaptionEvent::SourceFinal { segment: 2, text: String::new() },
                t(2, "[applause]", Final, 1),
                CaptionEvent::SourceFinal { segment: 1, text: String::new() },
                t(1, "Hello.", Final, 2),
            ],
            "the cue does not close or renumber the open caption"
        );
        let id = history::list(&dir, "").unwrap()[0].id.clone();
        let rows = history::load(&dir, &id).unwrap().segments;
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().any(|r| r.source.is_empty() && r.text == "[applause]" && r.start_ms == r.end_ms), "{rows:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pause_finishes_the_open_caption_and_sends_no_audio_until_resume() {
        let dir = std::env::temp_dir().join(format!("doot-engine-pause-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut config = config();
        config.history_dir = Some(dir.clone());
        let collected = Arc::new(Collect(Mutex::new(Vec::new())));
        let frames = Arc::new(AtomicUsize::new(0));
        let engine = Engine::with_provider(config, collected.clone(), Echo(frames.clone())).unwrap();
        let finals = || collected.0.lock().unwrap().iter().filter(|e| matches!(e, CaptionEvent::Translation { status: TranslationStatus::Final, .. })).count();
        let feed_until = |done: &dyn Fn() -> bool| {
            let waited = std::time::Instant::now();
            while !done() {
                assert!(waited.elapsed() < Duration::from_secs(5), "timed out: {:?}", collected.0.lock().unwrap());
                engine.push_audio(vec![0.1; 800], 16_000);
                std::thread::sleep(Duration::from_millis(10));
            }
        };

        feed_until(&|| frames.load(Ordering::SeqCst) > 0);
        engine.set_paused(true);
        engine.set_paused(true);
        feed_until(&|| finals() == 1);
        let before = frames.load(Ordering::SeqCst);
        for _ in 0..20 {
            engine.push_audio(vec![0.1; 800], 16_000);
            std::thread::sleep(Duration::from_millis(5));
        }
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(frames.load(Ordering::SeqCst), before, "no audio is sent while paused");

        engine.set_paused(false);
        feed_until(&|| frames.load(Ordering::SeqCst) > before);
        engine.stop();
        engine.set_paused(true); // after stop: no effect, no panic

        let events = collected.0.lock().unwrap().clone();
        assert!(!events.iter().any(|e| matches!(e, CaptionEvent::Error { .. })), "{events:?}");
        assert_eq!(events.iter().filter(|e| matches!(e, CaptionEvent::Status { .. })).count(), 1, "one connection, no notice: {events:?}");
        assert_eq!(finals(), 2, "{events:?}");
        let sessions = history::list(&dir, "").unwrap();
        assert_eq!((sessions.len(), sessions[0].segment_count), (1, 2), "resume continues the same History session");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
