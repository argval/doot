//! Gemini Live over WebSocket (`BidiGenerateContent`). With a target language
//! it runs Live Translate: one session returns the source transcript and the
//! translated caption. Without one it runs Transcribe Live.
//! Ported from doot-legacy's gateway (`services/gateway/src/speech/gemini/live.ts`),
//! whose use of the protocol was checked against the live service. This port
//! is checked against a local fake server; the live test needs a key.

use crate::audio::{SAMPLE_RATE, rms};
use crate::config::{EngineConfig, Secret};
use crate::context::Learned;
use crate::lag::{self, TranslationLag, sentences};
use crate::provider::{ProviderConnection, ProviderError, ProviderEvent, SendDelays, SpeechProvider, Timed};
use crate::relay;
use crate::text::{append_committed, drop_source_leaks, join_continuation, join_continuation_with_offset, merge_streaming, normalize, snapshot_after_committed, split_finished_prefix, split_sentence, text_after_committed};
use data_encoding::BASE64;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::mem::take;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::{Instant, sleep_until, timeout};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::header::AUTHORIZATION;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::{self, Message};

const ENDPOINT: &str = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent";
const TRANSLATE_MODEL: &str = "gemini-3.5-live-translate-preview";
const TRANSCRIBE_MODEL: &str = "gemini-3.5-transcribe-live";

/// Silence that ends an utterance. Brief hesitations stay in one utterance.
const SILENCE_MS: u32 = 700;
/// Audio kept before detected speech (Gemini's detection) or held back before an activity
/// (the core's). Gemini drops audio outside speech; live on 2026-11-13, 20 ms lost a word.
const PREFIX_PADDING_MS: u32 = 300;
/// Transcribe Live: an activity this long ends at the next quiet frame, and at the
/// hard cap in any case, so music under speech cannot keep one turn open forever.
const ACTIVITY_SOFT_MAX: Duration = Duration::from_secs(20);
const ACTIVITY_HARD_MAX: Duration = Duration::from_secs(30);
/// Continuous speech never reaches that silence. Once a caption is this long,
/// a finished sentence is split off as its own line.
pub(crate) const SOFT_SPLIT_MIN: Duration = Duration::from_millis(2_500);
/// Caption text trails its audio by about this much (doot-legacy's estimate, not measured here).
const CAPTION_LAG: Duration = Duration::from_millis(1_500);
/// Reconnect this long before the time the service announced it will disconnect.
const GO_AWAY_LEAD: Duration = Duration::from_secs(1);
/// Live Translate answers at least every ~2 s while it gets audio. This much
/// audible audio with no server message means the session is stuck.
const SERVER_SILENCE: Duration = Duration::from_secs(4);
/// This much audible audio with no new caption means the session is stuck.
const NO_CAPTION: Duration = Duration::from_secs(15);
const AUDIBLE_RMS: f32 = 0.01;
/// A send that cannot finish in this time means the socket is stuck.
const SEND_TIMEOUT: Duration = Duration::from_secs(10);
/// Audio a stalled session never answered is sent again to its replacement (6 s).
/// Live, doot-legacy saw Gemini absorb a 5 s backlog within ~15 s and then match real time.
const MAX_REPLAY_SAMPLES: usize = 6 * SAMPLE_RATE as usize;
/// Captions trail their audio by ~2 s, so keep that much after each one.
const REPLAY_TRAIL: Duration = Duration::from_millis(2_500);
/// After Stop, an open caption is done once its text has not changed for this long.
/// doot-legacy uses 450 ms; live, Live Translate's pieces came up to ~0.8 s apart, which cut the last words.
const CAPTION_QUIET: Duration = Duration::from_millis(1_000);
/// Longest wait after Stop for the last words of an open caption.
pub const FLUSH_CAP: Duration = Duration::from_secs(3);
/// App languages that Gemini Transcribe Live does not list (doot-legacy's set). Live Translate takes them.
const TRANSCRIBE_UNSUPPORTED: &[&str] = &["ak", "sq", "eu", "rw", "su", "zu", "kok", "ks", "sa", "sat", "mni", "brx", "mai", "doi"];

/// False for a source language that only Live Translate accepts, so captions
/// without translation cannot run in it.
pub fn transcribe_live_supports(language: &str) -> bool {
    let primary = language.split(['-', '_']).next().unwrap_or("").to_lowercase();
    !TRANSCRIBE_UNSUPPORTED.contains(&primary.as_str())
}

pub struct GeminiLive {
    /// The Gemini key, or the Doot session token in relay mode.
    api_key: Secret,
    endpoint: String,
    /// Relay mode: the token goes in a bearer header, and relay refusals are read.
    relay: bool,
    source: String,
    /// `None` = Transcribe Live.
    target: Option<String>,
    model: String,
    /// Live Translate session handle. A reconnect with it continues the same session.
    resume: Arc<Mutex<Option<String>>>,
    /// The spelling prompt before anything is learned: the hint and the glossary. Empty = none.
    base: String,
    /// The latest learned prompt (hint, glossary, and names). Empty = use `base`.
    learned: Mutex<String>,
    /// Audio a stalled session did not answer, for the next connection to send first.
    replay: Arc<Mutex<Vec<Timed>>>,
    /// Samples sent on all connections.
    sent: Arc<AtomicU64>,
    delays: SendDelays,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// Gemini's codes for the two app language ids that differ.
fn language_code(language: &str) -> &str {
    match language {
        "zh" => "zh-Hans",
        "pt" => "pt-BR",
        other => other,
    }
}

impl GeminiLive {
    pub fn new(config: &EngineConfig) -> Self {
        let default = if config.dst_lang.is_some() { TRANSLATE_MODEL } else { TRANSCRIBE_MODEL };
        Self {
            api_key: config.api_key.clone(),
            endpoint: config.relay.as_deref().map_or_else(|| ENDPOINT.into(), |base| relay::url(base, "/v1/live/gemini")),
            relay: config.relay.is_some(),
            source: config.src_lang.clone(),
            target: config.dst_lang.clone(),
            model: config.model.clone().unwrap_or_else(|| default.into()),
            resume: Arc::default(),
            base: Learned::default().speech_bias(&config.context_hint, &config.glossary),
            learned: Mutex::default(),
            replay: Arc::default(),
            sent: Arc::default(),
            delays: SendDelays::default(),
        }
    }

    /// The first message of a session, with the hint and glossary as spelling bias (doot-legacy's
    /// wording). A new session also gets the learned names; a resumed one keeps the base prompt, as in doot-legacy.
    fn setup(&self, handle: Option<&str>) -> Value {
        let mut setup = self.setup_fields(handle);
        let learned = if handle.is_none() { lock(&self.learned).clone() } else { String::new() };
        let prompt = if learned.is_empty() { self.base.clone() } else { learned };
        if !prompt.is_empty() {
            setup["setup"]["systemInstruction"] = json!({"parts": [{"text": prompt}]});
        }
        setup
    }

    /// Transcription and voice detection are fields of `setup` itself; the
    /// service rejects them inside `generationConfig`.
    fn setup_fields(&self, handle: Option<&str>) -> Value {
        let model = format!("models/{}", self.model);
        let auto_detection = json!({"automaticActivityDetection": {
            "disabled": false,
            "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
            "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
            "prefixPaddingMs": PREFIX_PADDING_MS,
            "silenceDurationMs": SILENCE_MS,
        }});
        let Some(target) = &self.target else {
            // An empty `languageCodes` list allows no language, so "auto" leaves it out.
            let mut transcription = json!({"mode": "smart"});
            if self.source != "auto" {
                transcription["languageCodes"] = json!([language_code(&self.source)]);
            }
            // The core marks speech itself (see `Activity`).
            return json!({"setup": {
                "model": model,
                "generationConfig": {"responseModalities": ["TEXT"]},
                "inputAudioTranscription": transcription,
                "realtimeInputConfig": {"automaticActivityDetection": {"disabled": true}},
            }});
        };
        json!({"setup": {
            "model": model,
            "inputAudioTranscription": {},
            "outputAudioTranscription": {},
            "sessionResumption": handle.map_or_else(|| json!({}), |h| json!({"handle": h})),
            "contextWindowCompression": {"slidingWindow": {}},
            "realtimeInputConfig": auto_detection,
            "generationConfig": {
                "responseModalities": ["AUDIO"],
                "translationConfig": {"targetLanguageCode": language_code(target), "echoTargetLanguage": true},
            },
        }})
    }

    /// Server and library text can repeat the request URL, which holds the key.
    fn redact(&self, text: impl ToString) -> String {
        let key = self.api_key.expose();
        if key.is_empty() { text.to_string() } else { text.to_string().replace(key, "***") }
    }

    /// Opens the socket, sends `setup`, and waits for `setupComplete`. The key goes in the URL;
    /// in relay mode the token goes in a bearer header instead.
    async fn open(&self, handle: Option<&str>) -> Result<ProviderConnection, ProviderError> {
        let request = if self.relay {
            let mut request = self.endpoint.as_str().into_client_request().map_err(|e| ProviderError::Rejected(e.to_string()))?;
            request.headers_mut().insert(AUTHORIZATION, relay::bearer(&self.api_key)?);
            request
        } else {
            let key: String = self.api_key.expose().bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { char::from(b).to_string() } else { format!("%{b:02X}") }).collect();
            format!("{}?key={key}", self.endpoint).into_client_request().map_err(|e| self.handshake_error(e))?
        };
        let (mut ws, _) = tokio_tungstenite::connect_async(request).await.map_err(|e| self.handshake_error(e))?;
        let transient = |e: tungstenite::Error| ProviderError::Connect(self.redact(e));
        ws.send(Message::Text(self.setup(handle).to_string().into())).await.map_err(transient)?;
        loop {
            match ws.next().await {
                Some(Ok(Message::Close(frame))) => return Err(self.close_error(frame)),
                Some(Ok(message)) => {
                    let Some(message) = json_of(&message) else { continue };
                    if message.get("setupComplete").is_some() {
                        break;
                    }
                    if let Some(error) = message.get("error") {
                        return Err(ProviderError::Rejected(self.redact(error["message"].as_str().unwrap_or("setup failed"))));
                    }
                }
                Some(Err(e)) => return Err(transient(e)),
                None => return Err(ProviderError::Connect("closed during setup".into())),
            }
        }
        let (audio, audio_rx) = mpsc::channel(64);
        let (event_tx, events) = mpsc::channel(32);
        let turn = Turn { sent: self.sent.clone(), delays: self.delays.clone(), ..Turn::new(&self.source, self.target.as_deref()) };
        let replay = take(&mut *lock(&self.replay));
        tokio::spawn(run_session(ws, audio_rx, event_tx, turn, self.resume.clone(), (replay, self.replay.clone()), self.relay));
        Ok(ProviderConnection { audio, events })
    }

    /// Sorts a failed handshake into permanent or transient by its status code (in relay mode,
    /// by the relay's refusal code).
    fn handshake_error(&self, e: tungstenite::Error) -> ProviderError {
        if self.relay && let Some(refusal) = relay::refused(&e) {
            return refusal;
        }
        let tungstenite::Error::Http(response) = &e else { return ProviderError::Connect(self.redact(e)) };
        let code = response.status().as_u16();
        let hint = match code {
            400 | 404 => "check the Gemini model and settings",
            401 | 403 => "check the Gemini API key and its model access",
            _ => return ProviderError::Connect(format!("HTTP {code}")),
        };
        ProviderError::Rejected(format!("HTTP {code}: {hint}"))
    }

    /// The service answers a bad key, model, or setup with close code 1007 or
    /// 1008 and a reason. Other codes (1011 server error, overload) can pass.
    /// In relay mode a relay close code comes first.
    fn close_error(&self, frame: Option<CloseFrame>) -> ProviderError {
        if let Some(refusal) = relay::closed(self.relay, frame.as_ref()) {
            return refusal;
        }
        let Some(frame) = frame else { return ProviderError::Connect("closed during setup".into()) };
        let code = u16::from(frame.code);
        let message = self.redact(format!("{code} {}", frame.reason));
        if matches!(code, 1007 | 1008) { ProviderError::Rejected(message) } else { ProviderError::Connect(message) }
    }
}

impl SpeechProvider for GeminiLive {
    async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
        if self.target.is_none() && !transcribe_live_supports(&self.source) {
            return Err(ProviderError::Rejected(format!(
                "Gemini Transcribe Live does not support the language \"{}\". Turn on translation or choose another language",
                self.source
            )));
        }
        let handle = lock(&self.resume).clone();
        let result = self.open(handle.as_deref()).await;
        match result {
            // The service may no longer accept the handle, and it would fail on
            // every attempt. Drop it and let the engine retry with a new session.
            Err(ProviderError::Rejected(message) | ProviderError::Connect(message)) if handle.is_some() => {
                *lock(&self.resume) = None;
                Err(ProviderError::Connect(message))
            }
            result => result,
        }
    }

    fn send_delays(&self) -> SendDelays {
        self.delays.clone()
    }

    fn sent_samples(&self) -> Arc<AtomicU64> {
        self.sent.clone()
    }

    /// Gemini cannot change the prompt of an open session, so the next new connection uses it.
    fn set_prompt(&self, prompt: String) {
        *lock(&self.learned) = prompt;
    }
}

/// The service sends its JSON in text frames or in binary frames.
pub(crate) fn json_of(message: &Message) -> Option<Value> {
    match message {
        Message::Text(text) => serde_json::from_str(text.as_str()).ok(),
        Message::Binary(bytes) => serde_json::from_slice(bytes).ok(),
        _ => None,
    }
}

fn audio_message(samples: &[f32]) -> String {
    let pcm: Vec<u8> = samples.iter().flat_map(|s| ((s.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes()).collect();
    format!(r#"{{"realtimeInput":{{"audio":{{"data":"{}","mimeType":"audio/pcm;rate={SAMPLE_RATE}"}}}}}}"#, BASE64.encode(&pcm))
}

/// A protobuf duration: "9.5s", or an object with `seconds` and `nanos`.
fn duration(value: &Value) -> Option<Duration> {
    let seconds = match value {
        Value::String(text) => text.trim_end_matches(['s', 'S']).parse::<f64>().ok()?,
        Value::Object(_) => value["seconds"].as_f64()? + value["nanos"].as_f64().unwrap_or(0.0) / 1e9,
        _ => return None,
    };
    seconds.is_finite().then(|| Duration::from_secs_f64(seconds.clamp(0.0, 86_400.0)))
}

pub(crate) type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// How a session ended.
enum End {
    /// The host dropped the audio side.
    Stopped,
    /// Ask the engine for a fresh connection at once.
    Renew,
    Lost(Option<String>),
    /// A relay close code that a new connection cannot fix.
    Failed(ProviderError),
}

/// What one server message asks the session to do.
enum Server {
    Events(Vec<ProviderEvent>),
    /// The service will disconnect after this long.
    GoAway(Duration),
    Failed(String),
}

fn on_server(message: &Value, turn: &mut Turn, resume: &Mutex<Option<String>>) -> Server {
    turn.stall.on_server_message();
    tracing::trace!(%message, "server message");
    if message["voiceActivity"]["type"] == "ACTIVITY_END" && let Some(activity) = &mut turn.activity {
        activity.end_confirmed();
    }
    if let Some(update) = message.get("sessionResumptionUpdate") {
        let handle = update["newHandle"].as_str().filter(|_| turn.target.is_some() && update["resumable"] == true);
        *lock(resume) = handle.map(str::to_owned);
    } else if let Some(error) = message.get("error").filter(|e| e.is_object()) {
        return Server::Failed(error["message"].as_str().unwrap_or("Gemini returned an error").to_owned());
    } else if let Some(left) = message.get("goAway").and_then(|g| duration(&g["timeLeft"])) {
        return Server::GoAway(left);
    } else if let Some(content) = message.get("serverContent") {
        return Server::Events(turn.on_content(content));
    }
    Server::Events(Vec::new())
}

pub(crate) type Sink = futures_util::stream::SplitSink<Ws, Message>;
pub(crate) type Stream = futures_util::stream::SplitStream<Ws>;

/// Sends audio and reads captions until the host stops, the service asks for
/// a new connection, or the socket fails. Always finishes the open caption first.
/// `replay.0` is audio the previous session left unanswered; it goes out first.
/// After a stall, this session leaves its own unanswered audio in `replay.1`.
/// With `relay`, relay close codes end the session with `Failed`.
async fn run_session(ws: Ws, mut audio: mpsc::Receiver<Timed>, events: mpsc::Sender<ProviderEvent>, mut turn: Turn, resume: Arc<Mutex<Option<String>>>, replay: (Vec<Timed>, Arc<Mutex<Vec<Timed>>>), relay: bool) {
    let (mut sink, mut stream) = ws.split();
    let (replayed, leftover) = replay;
    let mut renew_at: Option<Instant> = None;
    // A warning about this session goes out after its open caption is finished.
    let mut warning = None;
    if !replayed.is_empty() {
        tracing::info!(frames = replayed.len(), "replaying audio the stalled session did not answer");
    }
    let end = 'session: {
        // Replayed audio goes out first and does not count toward stall detection, as
        // in doot-legacy. A fresh turn has no caption yet, so sending it produces no events.
        for frame in replayed {
            if let Err(lost) = send(&mut sink, &mut turn, frame).await {
                break 'session lost;
            }
        }
        loop {
            let out = tokio::select! {
                frame = audio.recv() => {
                    let Some(frame) = frame else {
                        if turn.needs_flush() {
                            end_audio(&mut sink, &mut stream, &mut turn, &events, &resume, &mut renew_at).await;
                        }
                        break End::Stopped;
                    };
                    if frame.1.is_empty() {
                        // Pause or silence gate: the connection stays open for the audio that follows.
                        end_audio(&mut sink, &mut stream, &mut turn, &events, &resume, &mut renew_at).await;
                        turn.finish()
                    } else if let Some(problem) = turn.stall.on_audio(&frame.1) {
                        // The same stalled session state can stall again: start a new one,
                        // and give it the audio this one never answered, this frame included.
                        *lock(&resume) = None;
                        turn.replay.push(frame);
                        *lock(&leftover) = take(&mut turn.replay).into();
                        warning = Some(ProviderEvent::Warning(format!("Gemini {problem}; reconnecting")));
                        break End::Renew;
                    } else {
                        match send(&mut sink, &mut turn, frame).await {
                            Ok(out) => out,
                            Err(lost) => break lost,
                        }
                    }
                }
                message = stream.next() => match message {
                    Some(Ok(Message::Close(frame))) => match relay::closed(relay, frame.as_ref()) {
                        Some(problem) => break End::Failed(problem),
                        None => break End::Lost(frame.map(|f| format!("{} {}", u16::from(f.code), f.reason))),
                    },
                    Some(Ok(message)) => match json_of(&message).map(|m| on_server(&m, &mut turn, &resume)) {
                        Some(Server::Events(mut out)) => {
                            // Speech held while the service closed the last activity goes out now.
                            let held = turn.activity.as_mut().map(|a| a.released()).unwrap_or_default();
                            match send_marks(&mut sink, &mut turn, held).await {
                                Ok(more) => out.extend(more),
                                Err(lost) => break lost,
                            }
                            out
                        }
                        Some(Server::Failed(message)) => break End::Lost(Some(message)),
                        Some(Server::GoAway(left)) => {
                            tracing::info!(?left, "Gemini announced a disconnect");
                            renew_at.get_or_insert(Instant::now() + left.saturating_sub(GO_AWAY_LEAD));
                            continue;
                        }
                        None => continue,
                    },
                    Some(Err(e)) => break End::Lost(Some(e.to_string())),
                    None => break End::Lost(None),
                },
                _ = sleep_until(renew_at.unwrap_or_else(Instant::now)), if renew_at.is_some() => break End::Renew,
            };
            for event in out {
                if events.send(event).await.is_err() {
                    return;
                }
            }
            if let Some(lag) = turn.behind.take() {
                // Resuming could keep the backlog, and replaying it would add to it.
                *lock(&resume) = None;
                warning = Some(lag::skipped("Gemini", lag));
                break End::Renew;
            }
        }
    };
    for event in turn.finish().into_iter().chain(warning) {
        if events.send(event).await.is_err() {
            return;
        }
    }
    match end {
        End::Stopped => {
            drop(events); // the engine waits for this before it shuts down
            let _ = timeout(Duration::from_secs(1), sink.close()).await;
        }
        End::Renew => _ = events.send(ProviderEvent::Reconnect).await,
        End::Lost(reason) => _ = events.send(ProviderEvent::Closed(reason)).await,
        End::Failed(problem) => _ = events.send(ProviderEvent::Failed(problem)).await,
    }
}

async fn send_events(events: &mpsc::Sender<ProviderEvent>, out: Vec<ProviderEvent>) -> bool {
    for event in out {
        if events.send(event).await.is_err() {
            return false;
        }
    }
    true
}

/// On Stop or pause, sends a short silence (only with a caption open) and the end
/// of the audio, then reads the last words of the open caption until its text is quiet
/// for `CAPTION_QUIET`, the turn completes, or `FLUSH_CAP` passes.
/// Live, without the silence Live Translate dropped the last word of the speech.
/// Transcribe Live ends its open activity instead: `audioStreamEnd` is for automatic detection.
async fn end_audio(sink: &mut Sink, stream: &mut Stream, turn: &mut Turn, events: &mpsc::Sender<ProviderEvent>, resume: &Mutex<Option<String>>, renew_at: &mut Option<Instant>) {
    let _ = timeout(FLUSH_CAP, async {
        if let Some(activity) = &mut turn.activity {
            let marks = activity.finish();
            let Ok(out) = send_marks(sink, turn, marks).await else { return };
            if !send_events(events, out).await {
                return;
            }
        } else if turn.is_open() {
            let silence = vec![0.0; (SILENCE_MS as usize + 100) * SAMPLE_RATE as usize / 1000];
            if sink.send(Message::Text(audio_message(&silence).into())).await.is_err() {
                return;
            }
            turn.sent.fetch_add(silence.len() as u64, Ordering::Relaxed);
        }
        if turn.activity.is_none() {
            let end = json!({"realtimeInput": {"audioStreamEnd": true}}).to_string();
            if sink.send(Message::Text(end.into())).await.is_err() {
                return;
            }
        }
        if !turn.needs_flush() {
            return;
        }
        let wait = if turn.activity.as_ref().is_some_and(Activity::pending) { END_CONFIRM_WAIT } else { CAPTION_QUIET };
        let mut quiet = Instant::now() + wait;
        loop {
            let message = tokio::select! {
                message = stream.next() => message,
                _ = sleep_until(quiet) => {
                    let Some(activity) = turn.activity.as_mut().filter(|activity| activity.has_held_speech()) else { return };
                    tracing::warn!("Gemini did not confirm the end of speech during Stop; flushing held speech");
                    activity.end_confirmed();
                    let marks = activity.finish();
                    let Ok(out) = send_marks(sink, turn, marks).await else { return };
                    if !send_events(events, out).await {
                        return;
                    }
                    quiet = Instant::now() + CAPTION_QUIET;
                    continue;
                },
            };
            let Some(Ok(message)) = message else { return };
            match json_of(&message).map(|m| on_server(&m, turn, resume)) {
                Some(Server::Events(out)) => {
                    let mut changed = !out.is_empty();
                    if !send_events(events, out).await {
                        return;
                    }
                    let marks = turn.activity.as_mut().map(Activity::finish).unwrap_or_default();
                    let sent_audio = marks.iter().any(|mark| matches!(mark, Mark::Audio(_)));
                    let Ok(more) = send_marks(sink, turn, marks).await else { return };
                    changed |= !more.is_empty();
                    if !send_events(events, more).await {
                        return;
                    }
                    let buffered = turn.activity.as_ref().is_some_and(Activity::has_held_speech);
                    if !turn.is_open() && turn.ended_activities.is_empty() && !buffered && !sent_audio && changed {
                        return; // the turn completed
                    }
                    if changed || sent_audio {
                        quiet = Instant::now() + if buffered || sent_audio { END_CONFIRM_WAIT } else { CAPTION_QUIET };
                    }
                }
                Some(Server::GoAway(left)) => _ = renew_at.get_or_insert(Instant::now() + left.saturating_sub(GO_AWAY_LEAD)),
                Some(Server::Failed(_)) => return,
                _ => {}
            }
        }
    })
    .await;
}

/// Sends one audio frame, with Transcribe Live's activity marks around it.
async fn send(sink: &mut Sink, turn: &mut Turn, frame: Timed) -> Result<Vec<ProviderEvent>, End> {
    let Some(activity) = &mut turn.activity else { return send_audio(sink, turn, frame).await };
    let marks = activity.plan(frame);
    send_marks(sink, turn, marks).await
}

/// Sends activity marks and audio in order.
async fn send_marks(sink: &mut Sink, turn: &mut Turn, marks: Vec<Mark>) -> Result<Vec<ProviderEvent>, End> {
    let mut out = Vec::new();
    for item in marks {
        match item {
            Mark::Start { at } => {
                send_text(sink, ACTIVITY_START.into()).await?;
                turn.on_activity_start(at);
            }
            Mark::End { reason, span } => {
                send_text(sink, ACTIVITY_END.into()).await?;
                out.extend(turn.on_activity_end(reason, span));
            }
            Mark::Audio(frame) => out.extend(send_audio(sink, turn, frame).await?),
            Mark::PauseReached => out.extend(turn.on_pause_reached()),
        }
    }
    Ok(out)
}

async fn send_text(sink: &mut Sink, text: String) -> Result<(), End> {
    match timeout(SEND_TIMEOUT, sink.send(Message::Text(text.into()))).await {
        Ok(Ok(())) => Ok(()),
        Ok(Err(e)) => Err(End::Lost(Some(e.to_string()))),
        Err(_) => Err(End::Lost(Some("send timed out".into()))),
    }
}

/// Sends one audio frame and keeps it until a caption answers it.
async fn send_audio(sink: &mut Sink, turn: &mut Turn, (at, samples): Timed) -> Result<Vec<ProviderEvent>, End> {
    send_text(sink, audio_message(&samples)).await?;
    turn.delays.record(at);
    turn.sent.fetch_add(samples.len() as u64, Ordering::Relaxed);
    let out = turn.on_audio(at, samples.len());
    turn.replay.push((at, samples));
    Ok(out)
}

/// Audio sent but not answered yet, oldest first, at most `MAX_REPLAY_SAMPLES`.
#[derive(Default)]
struct Unanswered {
    frames: VecDeque<Timed>,
    samples: usize,
}

impl Unanswered {
    fn push(&mut self, frame: Timed) {
        self.samples += frame.1.len();
        self.frames.push_back(frame);
        while self.samples > MAX_REPLAY_SAMPLES && let Some((_, old)) = self.frames.pop_front() {
            self.samples -= old.len();
        }
    }

    /// A caption answered the audio up to `end`: keep only the last `REPLAY_TRAIL` before it.
    fn answered(&mut self, end: Instant) {
        let keep_from = end.checked_sub(REPLAY_TRAIL).unwrap_or(end);
        while self.frames.front().is_some_and(|(at, _)| *at < keep_from) && let Some((_, old)) = self.frames.pop_front() {
            self.samples -= old.len();
        }
    }
}

impl From<Unanswered> for Vec<Timed> {
    fn from(unanswered: Unanswered) -> Self {
        unanswered.frames.into()
    }
}

const ACTIVITY_START: &str = r#"{"realtimeInput":{"activityStart":{}}}"#;
const ACTIVITY_END: &str = r#"{"realtimeInput":{"activityEnd":{}}}"#;

/// Why a manually marked activity ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ActivityEnd {
    /// Natural silence (`SILENCE_MS`) or explicit pause/Stop.
    Pause,
    /// Forced length cap (`ACTIVITY_SOFT_MAX` / `ACTIVITY_HARD_MAX`) while speech may continue.
    Length,
}

/// Capture time span of audible speech inside an activity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct AudioSpan {
    pub(crate) start: Instant,
    pub(crate) end: Instant,
}

/// One step of the speech marks, in send order.
pub(crate) enum Mark {
    Start { at: Instant },
    End { reason: ActivityEnd, span: AudioSpan },
    Audio(Timed),
    /// Quiet after a forced length cut reached `SILENCE_MS` without speech resuming.
    PauseReached,
}

/// Explicit state machine for manually marked activities so impossible flag combinations
/// cannot exist. Held frames replay through `plan` after confirmation so silence cuts
/// and `PREFIX_PADDING_MS` stay exact.
enum ActivityPhase {
    Idle {
        preroll: VecDeque<Timed>,
        preroll_length: Duration,
        /// Quiet elapsed since the last loud frame of a forced length cut.
        after_length_cut: Option<Duration>,
    },
    Streaming {
        length: Duration,
        quiet: Duration,
        span: AudioSpan,
    },
    WaitingForEnd {
        held: VecDeque<Timed>,
        held_length: Duration,
        after_length_cut: Option<Duration>,
    },
    Ready {
        held: VecDeque<Timed>,
        after_length_cut: Option<Duration>,
    },
}

impl ActivityPhase {
    fn idle(after_length_cut: Option<Duration>) -> Self {
        Self::Idle { preroll: VecDeque::new(), preroll_length: Duration::ZERO, after_length_cut }
    }

    fn waiting_for_end(after_length_cut: Option<Duration>) -> Self {
        Self::WaitingForEnd { held: VecDeque::new(), held_length: Duration::ZERO, after_length_cut }
    }
}

/// Transcribe Live (and OpenAI transcription): the core marks speech, because Gemini's own
/// detection cut mid-sentence live and never transcribed the audio between its cuts.
/// Loud audio opens an activity; `SILENCE_MS` of quiet or the length caps close it.
pub(crate) struct Activity {
    phase: ActivityPhase,
    /// Gemini: live (2026-11-17) it ignored a start sent ~0.1 s after an end, before it confirmed
    /// that end ~0.9 s later, and transcribed nothing until a reconnect. So speech waits for `end_confirmed`.
    wait_for_end: bool,
}

impl Default for Activity {
    fn default() -> Self {
        Self { phase: ActivityPhase::idle(None), wait_for_end: false }
    }
}

/// Longest wait for the service to confirm an end; then the held speech starts an activity anyway.
const END_CONFIRM_WAIT: Duration = Duration::from_secs(2);
/// Upper bound on ended activities waiting for a final transcript when the model sends none.
const MAX_ENDED_ACTIVITIES: usize = 8;

fn frame_length(frame: &Timed) -> Duration {
    Duration::from_secs_f64(frame.1.len() as f64 / f64::from(SAMPLE_RATE))
}

fn has_speech(frames: &VecDeque<Timed>) -> bool {
    frames.iter().any(|(_, samples)| rms(samples) >= AUDIBLE_RMS)
}

/// Keeps the last `PREFIX_PADDING_MS` of held quiet audio; older audio goes out outside any activity.
fn trim_preroll(preroll: &mut VecDeque<Timed>, preroll_length: &mut Duration) -> Vec<Mark> {
    let mut out = Vec::new();
    while *preroll_length > Duration::from_millis(PREFIX_PADDING_MS.into()) && let Some(old) = preroll.pop_front() {
        *preroll_length -= frame_length(&old);
        out.push(Mark::Audio(old));
    }
    out
}

impl Activity {
    /// For a service that confirms each end (Gemini's `voiceActivity` `ACTIVITY_END`).
    pub(crate) fn confirmed() -> Self {
        Self { wait_for_end: true, ..Self::default() }
    }

    /// The messages for one frame, in send order.
    pub(crate) fn plan(&mut self, frame: Timed) -> Vec<Mark> {
        let mut out = self.released();
        let length = frame_length(&frame);
        let frame_span = AudioSpan { start: frame.0, end: frame.0 + length };
        let loud = rms(&frame.1) >= AUDIBLE_RMS;
        match &mut self.phase {
            ActivityPhase::Idle { preroll, preroll_length, after_length_cut } => {
                if !loud {
                    if let Some(quiet) = after_length_cut {
                        *quiet += length;
                        if *quiet >= Duration::from_millis(SILENCE_MS.into()) {
                            *after_length_cut = None;
                            out.push(Mark::PauseReached);
                        }
                    }
                    preroll.push_back(frame);
                    *preroll_length += length;
                    out.extend(trim_preroll(preroll, preroll_length));
                    return out;
                }
                out.extend(trim_preroll(preroll, preroll_length));
                let held = take(preroll);
                let held_len = *preroll_length;
                self.phase = ActivityPhase::Streaming { length: held_len, quiet: Duration::ZERO, span: frame_span };
                out.push(Mark::Start { at: frame_span.start });
                out.extend(held.into_iter().map(Mark::Audio));
            }
            ActivityPhase::WaitingForEnd { held, held_length, after_length_cut } => {
                if loud {
                    *after_length_cut = None;
                } else if let Some(quiet) = after_length_cut {
                    *quiet += length;
                    if *quiet >= Duration::from_millis(SILENCE_MS.into()) {
                        *after_length_cut = None;
                        out.push(Mark::PauseReached);
                    }
                }
                held.push_back(frame);
                *held_length += length;
                if *held_length >= END_CONFIRM_WAIT {
                    tracing::warn!("Gemini did not confirm the end of speech; starting the next anyway");
                    let ActivityPhase::WaitingForEnd { held, after_length_cut, .. } =
                        std::mem::replace(&mut self.phase, ActivityPhase::idle(None))
                    else {
                        unreachable!()
                    };
                    out.extend(self.replay_held(held, after_length_cut));
                }
                return out;
            }
            ActivityPhase::Streaming { .. } => {}
            ActivityPhase::Ready { .. } => unreachable!("released above"),
        }
        let ActivityPhase::Streaming { length: active_len, quiet, span } = &mut self.phase else { unreachable!() };
        out.push(Mark::Audio(frame));
        *active_len += length;
        if loud {
            *quiet = Duration::ZERO;
            span.end = span.end.max(frame_span.end);
        } else {
            *quiet += length;
        }
        let pause_end = *quiet >= Duration::from_millis(SILENCE_MS.into());
        let length_end = !pause_end && ((*active_len >= ACTIVITY_SOFT_MAX && !loud) || *active_len >= ACTIVITY_HARD_MAX);
        if pause_end || length_end {
            let reason = if pause_end { ActivityEnd::Pause } else { ActivityEnd::Length };
            let after_length_cut = length_end.then_some(*quiet);
            let end_span = *span;
            out.push(Mark::End { reason, span: end_span });
            self.phase = if self.wait_for_end { ActivityPhase::waiting_for_end(after_length_cut) } else { ActivityPhase::idle(after_length_cut) };
        }
        out
    }

    /// The service confirmed the last end, so `released` can replay held frames.
    pub(crate) fn end_confirmed(&mut self) {
        let phase = std::mem::replace(&mut self.phase, ActivityPhase::idle(None));
        self.phase = match phase {
            ActivityPhase::WaitingForEnd { held, held_length, after_length_cut } => {
                if has_speech(&held) {
                    ActivityPhase::Ready { held, after_length_cut }
                } else {
                    ActivityPhase::Idle { preroll: held, preroll_length: held_length, after_length_cut }
                }
            }
            other => other,
        };
    }

    /// Replays frames held during `WaitingForEnd` through `plan` once the end is confirmed.
    pub(crate) fn released(&mut self) -> Vec<Mark> {
        if !matches!(self.phase, ActivityPhase::Ready { .. }) {
            return Vec::new();
        }
        let ActivityPhase::Ready { held, after_length_cut } = std::mem::replace(&mut self.phase, ActivityPhase::idle(None)) else {
            unreachable!()
        };
        self.replay_held(held, after_length_cut)
    }

    /// Replays held frames from `Idle`, preserving silence boundaries, `PREFIX_PADDING_MS`, and ACK waits.
    fn replay_held(&mut self, held: VecDeque<Timed>, after_length_cut: Option<Duration>) -> Vec<Mark> {
        self.phase = ActivityPhase::idle(after_length_cut);
        let mut out = Vec::new();
        for frame in held {
            out.extend(self.plan(frame));
        }
        out
    }

    /// Pause or Stop for Gemini: send held speech once its preceding end is confirmed, then end it.
    fn finish(&mut self) -> Vec<Mark> {
        let mut marks = self.released();
        match &mut self.phase {
            ActivityPhase::Streaming { span, .. } => {
                let end_span = *span;
                self.phase = ActivityPhase::waiting_for_end(None);
                marks.push(Mark::End { reason: ActivityEnd::Pause, span: end_span });
            }
            ActivityPhase::Idle { after_length_cut, .. } => {
                if after_length_cut.take().is_some() {
                    marks.push(Mark::PauseReached);
                }
            }
            ActivityPhase::WaitingForEnd { held, after_length_cut, .. } => {
                if !has_speech(held) && after_length_cut.take().is_some() {
                    marks.push(Mark::PauseReached);
                }
            }
            _ => {}
        }
        marks
    }

    fn pending(&self) -> bool {
        !matches!(self.phase, ActivityPhase::Idle { .. })
    }

    fn has_held_speech(&self) -> bool {
        match &self.phase {
            ActivityPhase::WaitingForEnd { held, .. } | ActivityPhase::Ready { held, .. } => has_speech(held),
            _ => false,
        }
    }

    fn current_span(&self) -> Option<AudioSpan> {
        match self.phase {
            ActivityPhase::Streaming { span, .. } => Some(span),
            _ => None,
        }
    }

    /// OpenAI pause or Stop. Returns the open activity's speech span when it needs a commit.
    pub(crate) fn close(&mut self) -> Option<AudioSpan> {
        let span = match self.phase {
            ActivityPhase::Streaming { span, .. } => Some(span),
            _ => None,
        };
        self.phase = ActivityPhase::idle(None);
        span
    }
}

/// Detects a session that stays connected but stops answering.
#[derive(Default)]
struct Stall {
    translating: bool,
    /// Live Translate has answered on this connection. The wait for the first answer is normal.
    replying: bool,
    since_server: Duration,
    without_caption: Duration,
    /// Live Translate transcribed speech that it has not translated yet.
    untranslated: bool,
}

impl Stall {
    /// Counts audible audio. Returns the problem when the session looks stuck.
    fn on_audio(&mut self, samples: &[f32]) -> Option<&'static str> {
        if rms(samples) < AUDIBLE_RMS {
            return None;
        }
        let length = Duration::from_secs_f64(samples.len() as f64 / f64::from(SAMPLE_RATE));
        if self.replying {
            self.since_server += length;
            if self.since_server >= SERVER_SILENCE {
                return Some("stopped responding");
            }
            // Its own source transcript is the speech signal now, so music and
            // crowd noise do not count as unanswered audio.
            if !self.untranslated {
                return None;
            }
        }
        // ponytail: before the first answer, and in Transcribe Live, loudness
        // stands in for speech, so music can trigger a reconnect. Use a local
        // voice detector if that matters.
        self.without_caption += length;
        (self.without_caption >= NO_CAPTION).then_some("stopped returning captions")
    }

    fn on_server_message(&mut self) {
        if self.translating {
            self.replying = true;
            self.since_server = Duration::ZERO;
        }
    }

    fn on_caption(&mut self) {
        self.without_caption = Duration::ZERO;
        self.untranslated = false;
    }
}

#[derive(Debug, Clone, Copy)]
struct EndedActivity {
    reason: ActivityEnd,
    span: AudioSpan,
}

/// Caption state of one connection: merges the streamed pieces of the open
/// utterance and decides where it ends.
struct Turn {
    source_lang: String,
    /// `None` = Transcribe Live.
    target: Option<String>,
    /// Incomplete sentence tail carried over from a forced length cut (Transcribe Live only).
    carry: String,
    /// Real speech end of the activity that left `carry`, used if silence flushes `carry`.
    carry_end: Option<Instant>,
    source: String,
    translated: String,
    /// Text that soft splits already finished in the current Gemini turn.
    committed_source: String,
    committed_translated: String,
    /// The last `Partial` sent, so unchanged text is not sent again.
    emitted: (String, String),
    /// Audio time of the open caption's first text (real speech start in Transcribe Live).
    start: Option<Instant>,
    last_audio: Option<Instant>,
    /// Real speech start of the open Transcribe Live activity.
    active_start: Option<Instant>,
    /// Ended Transcribe Live activities awaiting their final transcript, oldest first.
    ended_activities: VecDeque<EndedActivity>,
    /// Set when `inputTranscription` already closed the activity so a trailing `turnComplete` is ignored.
    activity_finalized: bool,
    stall: Stall,
    replay: Unanswered,
    /// Samples sent to the service; shared with `GeminiLive` across connections.
    sent: Arc<AtomicU64>,
    delays: SendDelays,
    /// `Some` in Transcribe Live, where the core marks speech.
    activity: Option<Activity>,
    /// Live Translate: how far the translation trails the source in this turn.
    lag: TranslationLag,
    /// Set when the translation trails its audio by more than `lag::MAX_TRANSLATION_LAG`.
    behind: Option<Duration>,
}

impl Turn {
    fn new(source_lang: &str, target: Option<&str>) -> Self {
        Self {
            source_lang: source_lang.to_owned(),
            target: target.map(str::to_owned),
            carry: String::new(),
            carry_end: None,
            source: String::new(),
            translated: String::new(),
            committed_source: String::new(),
            committed_translated: String::new(),
            emitted: Default::default(),
            start: None,
            last_audio: None,
            active_start: None,
            ended_activities: VecDeque::new(),
            activity_finalized: false,
            stall: Stall { translating: target.is_some(), ..Stall::default() },
            replay: Unanswered::default(),
            sent: Arc::default(),
            delays: SendDelays::default(),
            activity: target.is_none().then(Activity::confirmed),
            lag: TranslationLag::default(),
            behind: None,
        }
    }

    fn on_activity_start(&mut self, at: Instant) {
        self.active_start = Some(at);
    }

    fn on_activity_end(&mut self, reason: ActivityEnd, span: AudioSpan) -> Vec<ProviderEvent> {
        self.active_start = None;
        let mut out = Vec::new();
        while self.ended_activities.len() >= MAX_ENDED_ACTIVITIES {
            if let Some(evicted) = self.ended_activities.pop_front()
                && evicted.reason == ActivityEnd::Pause
                && !self.carry.is_empty()
                && self.source.is_empty()
            {
                let end = self.carry_end.take().unwrap_or(evicted.span.end);
                let start = self.start.take().unwrap_or(end);
                let source = take(&mut self.carry);
                self.emitted = Default::default();
                out.push(ProviderEvent::Final { source, translation: String::new(), start, end: end.max(start) });
            }
        }
        self.ended_activities.push_back(EndedActivity { reason, span });
        out
    }

    /// Quiet after a forced length cut reached `SILENCE_MS`: prevent resumed speech from merging
    /// by upgrading an in-flight forced cut to `Pause`, or flushing an already-carried tail.
    fn on_pause_reached(&mut self) -> Vec<ProviderEvent> {
        if let Some(ended) = self.ended_activities.back_mut() {
            ended.reason = ActivityEnd::Pause;
            return Vec::new();
        }
        if !self.carry.is_empty() && self.source.is_empty() {
            let end = self.carry_end.take().unwrap_or_else(|| self.lagged_now());
            let start = self.start.take().unwrap_or(end);
            let source = take(&mut self.carry);
            self.emitted = Default::default();
            return vec![ProviderEvent::Final { source, translation: String::new(), start, end: end.max(start) }];
        }
        Vec::new()
    }

    fn on_audio(&mut self, at: Instant, samples: usize) -> Vec<ProviderEvent> {
        let end = at + Duration::from_secs_f64(samples as f64 / f64::from(SAMPLE_RATE));
        self.last_audio = Some(self.last_audio.map_or(end, |last| last.max(end)));
        let mut out = Vec::new();
        self.split_long(&mut out);
        out
    }

    fn on_content(&mut self, content: &Value) -> Vec<ProviderEvent> {
        let text = |key: &str| content[key]["text"].as_str().map(normalize).filter(|t| !t.is_empty());
        let mut out = Vec::new();
        if self.target.is_some() {
            if let Some(text) = text("inputTranscription") {
                self.on_input(&text, &mut out);
            }
            if let Some(text) = text("outputTranscription") {
                self.on_output(&text, &mut out);
            }
            if content["turnComplete"] == true {
                out.extend(self.finish());
            }
        } else {
            if let Some(text) = text("interimInputTranscription") {
                self.on_transcribe_interim(&text, &mut out);
            }
            if content.get("inputTranscription").is_some_and(|v| !v.is_null()) {
                let final_text = text("inputTranscription").unwrap_or_default();
                self.on_transcribe_final(&final_text, &mut out);
            }
            if content["turnComplete"] == true {
                self.on_transcribe_turn_complete(&mut out);
            }
        }
        out
    }

    /// Source transcript for Live Translate.
    fn on_input(&mut self, text: &str, out: &mut Vec<ProviderEvent>) {
        let relative = text_after_committed(text, &self.committed_source);
        let merged = if relative.is_empty() { relative } else { merge_streaming(&self.source, &relative, true, false) };
        if !merged.is_empty() && merged != self.source {
            self.source = merged;
            self.stall.untranslated = true;
            let at = self.last_audio.unwrap_or_else(Instant::now);
            self.lag.source(sentences(&format!("{} {}", self.committed_source, self.source)), at);
            self.show(out);
        }
    }

    /// Transcribe Live interim snapshot of the current activity. Replaces the current activity's
    /// uncommitted text while preserving any incomplete fragment carried from a forced length cut.
    fn on_transcribe_interim(&mut self, text: &str, out: &mut Vec<ProviderEvent>) {
        self.activity_finalized = false;
        let relative = snapshot_after_committed(text, &self.committed_source);
        if relative != self.source {
            self.source = relative;
            self.on_caption();
            self.show(out);
        }
    }

    /// Transcribe Live final transcript for one ended activity. Finalizes on a pause boundary;
    /// on a forced length cut, emits any finished sentences and carries an incomplete tail forward.
    fn on_transcribe_final(&mut self, text: &str, out: &mut Vec<ProviderEvent>) {
        if !text.is_empty() {
            self.on_caption();
        }
        let relative = snapshot_after_committed(text, &self.committed_source);
        self.close_transcribe_activity(relative, out);
        self.activity_finalized = true;
    }

    /// Handles `turnComplete` in Transcribe Live only when no `inputTranscription` already closed the activity.
    fn on_transcribe_turn_complete(&mut self, out: &mut Vec<ProviderEvent>) {
        if std::mem::take(&mut self.activity_finalized) {
            return;
        }
        if self.source.is_empty() && self.ended_activities.is_empty() {
            return;
        }
        let relative = take(&mut self.source);
        self.close_transcribe_activity(relative, out);
    }

    /// Applies sentence-boundary rules when a Transcribe Live activity completes.
    fn close_transcribe_activity(&mut self, relative: String, out: &mut Vec<ProviderEvent>) {
        let ended = self.ended_activities.pop_front();
        let reason = ended.map_or(ActivityEnd::Pause, |e| e.reason);
        let end = ended.map(|e| e.span.end).unwrap_or_else(|| self.lagged_now());
        let start = self.start.take().or_else(|| ended.map(|e| e.span.start)).unwrap_or(end);
        let end = end.max(start);
        let combined = join_continuation(&self.carry, &relative);
        self.carry.clear();
        self.source.clear();
        self.committed_source.clear();
        match reason {
            ActivityEnd::Pause => {
                self.carry_end = None;
                if !combined.is_empty() {
                    if combined != self.emitted.0 {
                        out.push(ProviderEvent::Partial { source: combined.clone(), translation: String::new() });
                    }
                    out.push(ProviderEvent::Final { source: combined, translation: String::new(), start, end });
                }
                self.emitted = Default::default();
            }
            ActivityEnd::Length => {
                let (finished, tail) = split_finished_prefix(&combined);
                if !finished.is_empty() {
                    if tail.is_empty() && finished != self.emitted.0 {
                        out.push(ProviderEvent::Partial { source: finished.clone(), translation: String::new() });
                    }
                    out.push(ProviderEvent::Final { source: finished, translation: String::new(), start, end });
                    if !tail.is_empty() {
                        self.carry = tail;
                        self.start = Some(end);
                        self.carry_end = Some(end);
                        self.emitted = (self.carry.clone(), String::new());
                        out.push(ProviderEvent::Partial { source: self.carry.clone(), translation: String::new() });
                    } else {
                        self.carry_end = None;
                        self.emitted = Default::default();
                    }
                } else if !tail.is_empty() {
                    self.carry = tail;
                    self.start = Some(start);
                    self.carry_end = Some(end);
                    if self.carry != self.emitted.0 {
                        self.emitted = (self.carry.clone(), String::new());
                        out.push(ProviderEvent::Partial { source: self.carry.clone(), translation: String::new() });
                    }
                } else {
                    self.carry_end = None;
                    self.emitted = Default::default();
                }
            }
        }
    }

    /// Translated caption (Live Translate only). The stream sends new pieces.
    fn on_output(&mut self, text: &str, out: &mut Vec<ProviderEvent>) {
        let target = self.target.clone().unwrap_or_default();
        let incoming = drop_source_leaks(text, &target, &self.source_lang);
        let relative = text_after_committed(&incoming, &self.committed_translated);
        if relative.is_empty() {
            return;
        }
        // The pieces are already translated: an emphatic repeat in the first one is real.
        let merged = drop_source_leaks(&merge_streaming(&self.translated, &relative, false, true), &target, &self.source_lang);
        if merged.is_empty() || merged == self.translated {
            return;
        }
        self.on_caption();
        self.translated = merged;
        self.check_lag();
        self.show(out);
    }

    /// Measures the lag when a translated sentence finishes (see `lag`).
    fn check_lag(&mut self) {
        let at = self.last_audio.unwrap_or_else(Instant::now);
        if let Some(lag) = self.lag.translated(sentences(&format!("{} {}", self.committed_translated, self.translated)), at) {
            self.behind = Some(lag);
        }
    }

    /// New caption text answers the audio sent so far.
    fn on_caption(&mut self) {
        self.stall.on_caption();
        if let Some(end) = self.last_audio {
            self.replay.answered(end);
        }
    }

    /// Sends the changed text, then splits off a finished sentence if the caption is long.
    fn show(&mut self, out: &mut Vec<ProviderEvent>) {
        let start_time = self.activity_start().unwrap_or_else(|| self.lagged_now());
        self.start.get_or_insert(start_time);
        let source = if self.target.is_some() { self.source.clone() } else { join_continuation(&self.carry, &self.source) };
        let text = (source, self.translated.clone());
        if text != self.emitted {
            self.emitted = text.clone();
            out.push(ProviderEvent::Partial { source: text.0, translation: text.1 });
        }
        self.split_long(out);
    }

    /// Real audio start of the active or oldest pending Transcribe Live activity, when known.
    fn activity_start(&self) -> Option<Instant> {
        if self.target.is_some() {
            return None;
        }
        self.active_start
            .or_else(|| self.ended_activities.front().map(|e| e.span.start))
            .or_else(|| self.activity.as_ref().and_then(Activity::current_span).map(|s| s.start))
    }

    /// End of the audio sent so far, moved back by the caption lag.
    fn lagged_now(&self) -> Instant {
        let last = self.last_audio.unwrap_or_else(Instant::now);
        last.checked_sub(CAPTION_LAG).unwrap_or(last)
    }

    /// Splits only at a sentence end, so elapsed time never cuts a sentence in half.
    fn split_long(&mut self, out: &mut Vec<ProviderEvent>) {
        let Some(start) = self.start else { return };
        let mut end = self.lagged_now().max(start);
        if self.target.is_none()
            && let Some(span) = self.activity.as_ref().and_then(Activity::current_span)
        {
            end = end.min(span.end).max(start);
        }
        if end - start < SOFT_SPLIT_MIN {
            return;
        }
        if self.target.is_some() {
            let Some((done, rest)) = split_sentence(&self.translated) else { return };
            // The two streams are not aligned, and the source runs ahead. One translated
            // sentence finished, so the line gets one source sentence; the rest moves on
            // with the next line. A source with no finished sentence goes whole.
            let (source, source_rest) = split_sentence(&self.source).unwrap_or_else(|| (take(&mut self.source), String::new()));
            self.source = source_rest;
            self.committed_translated = append_committed(&self.committed_translated, &done);
            self.committed_source = append_committed(&self.committed_source, &source);
            self.translated = rest;
            out.push(ProviderEvent::Final { source, translation: done, start, end });
            self.start = Some(end);
            self.emitted = (self.source.clone(), self.translated.clone());
            out.push(ProviderEvent::Partial { source: self.source.clone(), translation: self.translated.clone() });
        } else {
            let (display, next_offset) = join_continuation_with_offset(&self.carry, &self.source);
            let Some((done, rest)) = split_sentence(&display) else { return };
            if done.len() > next_offset {
                let activity_done = done[next_offset..].trim();
                if !activity_done.is_empty() {
                    self.committed_source = append_committed(&self.committed_source, activity_done);
                }
            }
            self.carry.clear();
            self.carry_end = None;
            self.source = rest;
            out.push(ProviderEvent::Final { source: done, translation: String::new(), start, end });
            self.start = Some(end);
            self.emitted = (self.source.clone(), String::new());
            out.push(ProviderEvent::Partial { source: self.source.clone(), translation: String::new() });
        }
    }

    fn is_open(&self) -> bool {
        !self.carry.is_empty() || !self.source.is_empty() || !self.translated.is_empty()
    }

    /// True when Stop or Pause should wait for in-flight server captions before closing.
    fn needs_flush(&self) -> bool {
        if self.activity.is_some() {
            self.activity.as_ref().is_some_and(Activity::pending) || !self.ended_activities.is_empty() || !self.source.is_empty()
        } else {
            self.is_open()
        }
    }

    /// Ends the open caption (Live Translate `turnComplete`, pause, Stop, or connection end).
    fn finish(&mut self) -> Vec<ProviderEvent> {
        let end = if self.target.is_none() {
            if self.source.is_empty() && let Some(carry_end) = self.carry_end.take() {
                carry_end
            } else if let Some(ended) = self.ended_activities.back() {
                ended.span.end
            } else if let Some(span) = self.activity.as_ref().and_then(Activity::current_span) {
                span.end
            } else {
                self.lagged_now()
            }
        } else {
            self.lagged_now()
        };
        let start = self.start.take().or_else(|| self.activity_start()).unwrap_or(end);
        let source = join_continuation(&self.carry, &self.source);
        let translation = take(&mut self.translated);
        self.carry.clear();
        self.carry_end = None;
        self.source.clear();
        self.committed_source.clear();
        self.committed_translated.clear();
        self.emitted = Default::default();
        self.ended_activities.clear();
        self.active_start = None;
        self.activity_finalized = false;
        self.lag = TranslationLag::default();
        if source.is_empty() && translation.is_empty() {
            return Vec::new();
        }
        vec![ProviderEvent::Final { source, translation, start, end: end.max(start) }]
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

    fn partial(source: &str, translation: &str) -> ProviderEvent {
        ProviderEvent::Partial { source: source.into(), translation: translation.into() }
    }

    /// `Final` texts, without the times.
    fn finals(events: &[ProviderEvent]) -> Vec<(&str, &str)> {
        events.iter().filter_map(|e| if let ProviderEvent::Final { source, translation, .. } = e { Some((source.as_str(), translation.as_str())) } else { None }).collect()
    }

    fn output(text: &str) -> Value {
        json!({"outputTranscription": {"text": text}})
    }

    fn live(config: &EngineConfig, hint: &str) -> GeminiLive {
        GeminiLive::new(&EngineConfig { context_hint: hint.into(), ..config.clone() })
    }

    #[test]
    fn live_translate_merges_pieces_and_ends_on_turn_complete() {
        let mut turn = Turn::new("es", Some("en"));
        assert_eq!(turn.on_content(&output("It is an incredible")), vec![partial("", "It is an incredible")]);
        assert_eq!(turn.on_content(&json!({"inputTranscription": {"text": "Es una oportunidad increíble"}})), vec![partial("Es una oportunidad increíble", "It is an incredible")]);
        assert_eq!(turn.on_content(&output(" opportunity ")), vec![partial("Es una oportunidad increíble", "It is an incredible opportunity")]);
        // Source-language speech in the translated stream is dropped.
        assert!(turn.on_content(&output("Esta ley aun vigente permite arrestar y deportar a migrantes")).is_empty());
        let end = turn.on_content(&json!({"turnComplete": true}));
        assert_eq!(finals(&end), vec![("Es una oportunidad increíble", "It is an incredible opportunity")]);
        assert!(turn.on_content(&json!({"turnComplete": true})).is_empty(), "an empty turn sends nothing");
        // The next turn starts clean.
        assert_eq!(turn.on_content(&output("Goodbye")), vec![partial("", "Goodbye")]);
    }

    #[test]
    fn long_caption_splits_at_a_sentence_end() {
        let mut turn = Turn::new("es", Some("en"));
        let second = SAMPLE_RATE as usize;
        let t0 = Instant::now();
        turn.on_audio(t0, 2 * second);
        assert_eq!(turn.on_content(&output("He shoots. He scores")), vec![partial("", "He shoots. He scores")], "too short to split");
        let events = turn.on_audio(t0 + Duration::from_secs(2), 3 * second);
        assert_eq!(finals(&events), vec![("", "He shoots.")]);
        assert_eq!(events.last(), Some(&partial("", "He scores")), "the rest opens the next caption");
        let ProviderEvent::Final { start, end, .. } = events[0] else { panic!("{events:?}") };
        assert_eq!(end - start, Duration::from_secs(3), "the caption spans its audio");
        assert!(turn.on_audio(t0 + Duration::from_secs(5), second).is_empty(), "the rest is too short to split again");
        let rest = turn.on_content(&json!({"turnComplete": true}));
        assert_eq!(finals(&rest), vec![("", "He scores")]);
        let ProviderEvent::Final { start: next, .. } = rest[0] else { panic!("{rest:?}") };
        assert_eq!(next, end, "the next caption starts where the split one ended");
    }

    /// Real session, 2026-11-12: the source ran ahead, so each original line ended
    /// with the first words of the next sentence.
    #[test]
    fn a_split_keeps_the_next_sentences_source_for_the_next_line() {
        let mut turn = Turn::new("fr", Some("en"));
        let t0 = Instant::now();
        turn.on_audio(t0, 2 * SAMPLE_RATE as usize);
        turn.on_content(&json!({
            "inputTranscription": {"text": "mais le gouvernement cherche à inverser la tendance. Alors la centrale fait que"},
            "outputTranscription": {"text": "but the government is trying to reverse the trend. So the plant"},
        }));
        let events = turn.on_audio(t0 + Duration::from_secs(2), 3 * SAMPLE_RATE as usize);
        assert_eq!(finals(&events), vec![("mais le gouvernement cherche à inverser la tendance.", "but the government is trying to reverse the trend.")]);
        assert_eq!(events.last(), Some(&partial("Alors la centrale fait que", "So the plant")));
        // The next source piece continues the carried-over words.
        let next = turn.on_content(&json!({"inputTranscription": {"text": " cela est la première"}}));
        assert_eq!(next, vec![partial("Alors la centrale fait que cela est la première", "So the plant")]);

        // A second finished source sentence also waits for its own translation.
        let mut turn = Turn::new("es", Some("en"));
        turn.on_audio(t0, 2 * SAMPLE_RATE as usize);
        turn.on_content(&json!({
            "inputTranscription": {"text": "Es muy interesante. Gracias por escuchar."},
            "outputTranscription": {"text": "It is very interesting. Thanks"},
        }));
        let events = turn.on_audio(t0 + Duration::from_secs(2), 3 * SAMPLE_RATE as usize);
        assert_eq!(finals(&events), vec![("Es muy interesante.", "It is very interesting.")]);
        assert_eq!(events.last(), Some(&partial("Gracias por escuchar.", "Thanks")));
    }

    #[test]
    fn translation_lag_is_measured_per_sentence_across_splits() {
        let second = SAMPLE_RATE as usize;
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut turn = Turn::new("en", Some("es"));
        // Each translation follows its source sentence by ~3 s; splits move text to the committed part.
        turn.on_audio(at(0), 2 * second);
        turn.on_content(&json!({"inputTranscription": {"text": "One. Two"}}));
        for s in 2..30 {
            turn.on_audio(at(s), second);
            if s % 3 == 0 {
                turn.on_content(&json!({"inputTranscription": {"text": format!(". S{s} ")}}));
                turn.on_content(&output(&format!("T{s}. ")));
            }
        }
        assert_eq!(turn.behind, None, "a translation that keeps up is not behind");

        let mut turn = Turn::new("en", Some("es"));
        turn.on_audio(at(0), 2 * second);
        turn.on_content(&json!({"inputTranscription": {"text": "One. Two. Three. Four"}}));
        turn.on_audio(at(9), second);
        turn.on_content(&output("Uno. Dos"));
        assert_eq!(turn.behind, None, "8 s behind is under the limit");
        turn.on_audio(at(12), second);
        turn.on_content(&output(". Tres. Cuatro"));
        assert_eq!(turn.behind, Some(Duration::from_secs(11)));
        assert!(turn.on_content(&json!({"turnComplete": true})).len() == 1);
        turn.behind = None;
        turn.on_content(&json!({"inputTranscription": {"text": "Five. Six"}}));
        turn.on_audio(at(20), second);
        turn.on_content(&output("Cinco. Seis"));
        assert_eq!(turn.behind, None, "a new turn starts its count again");
    }

    #[test]
    fn transcribe_live_uses_interim_and_final_transcripts() {
        let mut turn = Turn::new("en", None);
        assert_eq!(turn.on_content(&json!({"interimInputTranscription": {"text": "Hello wor"}})), vec![partial("Hello wor", "")]);
        let end = turn.on_content(&json!({"inputTranscription": {"text": "Hello world."}}));
        assert_eq!(finals(&end), vec![("Hello world.", "")]);
        assert!(turn.on_content(&output("ignored")).is_empty());
    }

    /// Real capture, 2026-11-12: in a long turn the interim text is a snapshot of
    /// the whole turn, and it re-spaces earlier words. It must replace the caption.
    #[test]
    fn transcribe_live_interim_snapshots_replace_the_caption() {
        let mut turn = Turn::new("en", None);
        let interim = |text: &str| json!({"interimInputTranscription": {"text": text}});
        turn.on_content(&interim("Today we are going to"));
        assert_eq!(turn.on_content(&interim("Today we aregoing to talk about")), vec![partial("Today we aregoing to talk about", "")]);
        assert_eq!(turn.on_content(&interim("Today we are going to talk")), vec![partial("Today we are going to talk", "")], "a shorter snapshot still replaces");
    }

    #[test]
    fn stuck_sessions_are_detected_from_audible_audio() {
        let loud = vec![0.5; SAMPLE_RATE as usize]; // 1 s
        let mut stall = Stall { translating: true, ..Stall::default() };
        assert_eq!(stall.on_audio(&vec![0.0; 100 * SAMPLE_RATE as usize]), None, "silence never counts");
        for _ in 0..14 {
            assert_eq!(stall.on_audio(&loud), None);
        }
        assert_eq!(stall.on_audio(&loud), Some("stopped returning captions"), "15 s before the first answer");

        let mut stall = Stall { translating: true, ..Stall::default() };
        stall.on_server_message();
        for _ in 0..3 {
            assert_eq!(stall.on_audio(&loud), None);
        }
        assert_eq!(stall.on_audio(&loud), Some("stopped responding"), "4 s with no server message");

        // Music while the service keeps answering is fine until it hears speech it does not translate.
        let mut stall = Stall { translating: true, ..Stall::default() };
        for _ in 0..40 {
            stall.on_server_message();
            assert_eq!(stall.on_audio(&loud), None);
        }
        stall.untranslated = true;
        let stuck = (0..15).filter_map(|_| {
            stall.on_server_message();
            stall.on_audio(&loud)
        });
        assert_eq!(stuck.collect::<Vec<_>>(), vec!["stopped returning captions"]);
    }

    #[test]
    fn a_new_session_uses_the_learned_prompt_and_a_resumed_one_keeps_the_hint() {
        let gemini = live(&EngineConfig::new("es", Some("en".into()), Secret::new("k")), "La Liga");
        gemini.set_prompt("Names heard so far: Mbappé. Prefer these spellings.".into());
        let instruction = |setup: Value| setup["setup"]["systemInstruction"]["parts"][0]["text"].as_str().map(String::from);
        assert_eq!(instruction(gemini.setup(None)).as_deref(), Some("Names heard so far: Mbappé. Prefer these spellings."));
        assert_eq!(instruction(gemini.setup(Some("h"))).as_deref(), Some("The listener is watching or listening to: La Liga. Prefer these spellings."));
    }

    #[test]
    fn the_glossary_is_in_the_first_setup_and_in_a_resumed_one() {
        let config = EngineConfig { glossary: vec!["Mbappé".into(), "Vinícius".into()], ..EngineConfig::new("es", None, Secret::new("k")) };
        let instruction = |setup: Value| setup["setup"]["systemInstruction"]["parts"][0]["text"].as_str().map(String::from);
        let expected = "Known names and terms: Mbappé, Vinícius. Prefer these spellings.";
        let gemini = live(&config, "");
        assert_eq!(instruction(gemini.setup(None)).as_deref(), Some(expected), "no hint and no learning");
        assert_eq!(instruction(gemini.setup(Some("h"))).as_deref(), Some(expected));
    }

    #[test]
    fn durations_and_setup_follow_the_protocol() {
        assert_eq!(duration(&json!("9.5s")), Some(Duration::from_millis(9_500)));
        assert_eq!(duration(&json!({"seconds": 2, "nanos": 500_000_000})), Some(Duration::from_millis(2_500)));
        assert_eq!(duration(&json!(null)), None);

        let config = |src: &str, dst: Option<&str>| EngineConfig::new(src, dst.map(String::from), Secret::new("k"));
        let transcribe = live(&config("pt", None), "").setup(None);
        assert_eq!(transcribe["setup"]["model"], "models/gemini-3.5-transcribe-live");
        assert_eq!(transcribe["setup"]["inputAudioTranscription"], json!({"mode": "smart", "languageCodes": ["pt-BR"]}));
        let auto = live(&config("auto", None), "").setup(None);
        let same = live(&config("en", Some("EN")), "").setup(None);
        assert_eq!(same["setup"]["model"], "models/gemini-3.5-transcribe-live", "the same language on both sides only transcribes");
        assert_eq!(auto["setup"]["inputAudioTranscription"], json!({"mode": "smart"}));
        let translate = live(&config("auto", Some("zh")), "").setup(None);
        assert_eq!(translate["setup"]["generationConfig"]["translationConfig"]["targetLanguageCode"], "zh-Hans");
        assert!(translate["setup"].get("systemInstruction").is_none(), "no hint, no instruction");

        let hint = json!({"parts": [{"text": "The listener is watching or listening to: El Clásico. Prefer these spellings."}]});
        for gemini in [live(&config("es", Some("en")), "El Clásico"), live(&config("es", None), "El Clásico")] {
            assert_eq!(gemini.setup(None)["setup"]["systemInstruction"], hint);
            assert_eq!(gemini.setup(Some("handle"))["setup"]["systemInstruction"], hint, "a resumed session keeps the hint");
        }
    }

    #[test]
    fn unanswered_audio_is_capped_and_trimmed_by_captions() {
        let t0 = Instant::now();
        let second = SAMPLE_RATE as usize;
        let mut unanswered = Unanswered::default();
        for i in 0..8 {
            unanswered.push((t0 + Duration::from_secs(i), vec![0.0; second]));
        }
        assert_eq!((unanswered.frames.len(), unanswered.samples), (6, 6 * second), "at most 6 s, oldest dropped");
        unanswered.answered(t0 + Duration::from_secs(8));
        let kept: Vec<_> = unanswered.frames.iter().map(|(at, _)| *at - t0).collect();
        assert_eq!(kept, [Duration::from_secs(6), Duration::from_secs(7)], "audio from 2.5 s before the caption on stays");
        assert_eq!(unanswered.samples, 2 * second);
    }

    pub(crate) type ServerWs = tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>;

    /// Loopback stand-in for the service. The test drives each accepted socket by hand.
    pub(crate) async fn fake_service() -> (String, mpsc::Receiver<ServerWs>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = format!("ws://{}/live", listener.local_addr().unwrap());
        let (tx, rx) = mpsc::channel(4);
        tokio::spawn(async move {
            while let Ok((tcp, _)) = listener.accept().await {
                let ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                if tx.send(ws).await.is_err() {
                    return;
                }
            }
        });
        (endpoint, rx)
    }

    pub(crate) async fn next_json(server: &mut ServerWs) -> Value {
        json_of(&server.next().await.unwrap().unwrap()).unwrap()
    }

    pub(crate) async fn say(server: &mut ServerWs, message: Value) {
        server.send(Message::Text(message.to_string().into())).await.unwrap();
    }

    fn provider(endpoint: String) -> Arc<GeminiLive> {
        let config = EngineConfig::new("es", Some("en".into()), Secret::new("secret-key"));
        Arc::new(GeminiLive { endpoint, ..live(&config, "") })
    }

    #[tokio::test]
    async fn session_streams_audio_and_captions_then_resumes_after_go_away() {
        let (endpoint, mut sockets) = fake_service().await;
        let gemini = provider(endpoint);
        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        let setup = next_json(&mut server).await;
        assert_eq!(setup["setup"]["model"], "models/gemini-3.5-live-translate-preview");
        assert_eq!(setup["setup"]["generationConfig"]["translationConfig"], json!({"targetLanguageCode": "en", "echoTargetLanguage": true}));
        assert_eq!(setup["setup"]["sessionResumption"], json!({}));
        assert_eq!(setup["setup"]["realtimeInputConfig"]["automaticActivityDetection"]["silenceDurationMs"], 700);
        assert_eq!(setup["setup"]["realtimeInputConfig"]["automaticActivityDetection"]["prefixPaddingMs"], 300, "20 ms lost words live");
        // The real service sends JSON in binary frames.
        server.send(Message::Binary(br#"{"setupComplete":{}}"#.to_vec().into())).await.unwrap();
        let mut session = connecting.await.unwrap().expect("setup completes");

        session.audio.send((Instant::now() - Duration::from_millis(50), vec![0.5, -0.5, 2.0])).await.unwrap();
        let audio = next_json(&mut server).await;
        assert_eq!(audio["realtimeInput"]["audio"]["mimeType"], "audio/pcm;rate=16000");
        let pcm = BASE64.decode(audio["realtimeInput"]["audio"]["data"].as_str().unwrap().as_bytes()).unwrap();
        assert_eq!(pcm, [0xFF, 0x3F, 0x01, 0xC0, 0xFF, 0x7F], "16-bit little-endian PCM, clamped");

        say(&mut server, json!({"sessionResumptionUpdate": {"resumable": true, "newHandle": "handle-1"}})).await;
        say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "Hola"}, "outputTranscription": {"text": "Hello"}}})).await;
        say(&mut server, json!({"serverContent": {"turnComplete": true}})).await;
        assert_eq!(session.events.recv().await, Some(partial("Hola", "")));
        assert_eq!(session.events.recv().await, Some(partial("Hola", "Hello")));
        let done = session.events.recv().await.unwrap();
        assert_eq!(finals(std::slice::from_ref(&done)), vec![("Hola", "Hello")]);
        assert!(matches!(gemini.send_delays().snapshot().as_slice(), [ms] if *ms >= 50));

        say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "cut off"}}})).await;
        assert_eq!(session.events.recv().await, Some(partial("", "cut off")));
        say(&mut server, json!({"goAway": {"timeLeft": "1s"}})).await;
        let done = session.events.recv().await.unwrap();
        assert_eq!(finals(std::slice::from_ref(&done)), vec![("", "cut off")], "the open caption is finished before the reconnect");
        assert_eq!(session.events.recv().await, Some(ProviderEvent::Reconnect));
        assert_eq!(session.events.recv().await, None);

        // The reconnect offers the handle. A refused handle is dropped and the failure is transient.
        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        assert_eq!(next_json(&mut server).await["setup"]["sessionResumption"], json!({"handle": "handle-1"}));
        server.close(Some(CloseFrame { code: CloseCode::Policy, reason: "handle expired".into() })).await.unwrap();
        assert!(matches!(connecting.await.unwrap(), Err(ProviderError::Connect(m)) if m == "1008 handle expired"));

        // Without a handle, the same close code is a permanent rejection, and the key is never shown.
        let connecting = tokio::spawn(async move { gemini.connect().await });
        let mut server = sockets.recv().await.unwrap();
        assert_eq!(next_json(&mut server).await["setup"]["sessionResumption"], json!({}));
        server.close(Some(CloseFrame { code: CloseCode::Policy, reason: "bad key secret-key".into() })).await.unwrap();
        assert!(matches!(connecting.await.unwrap(), Err(ProviderError::Rejected(m)) if m == "1008 bad key ***"));
    }

    /// Samples in one audio message.
    async fn audio_samples(server: &mut ServerWs) -> usize {
        let audio = next_json(server).await;
        BASE64.decode(audio["realtimeInput"]["audio"]["data"].as_str().unwrap().as_bytes()).unwrap().len() / 2
    }

    #[tokio::test]
    async fn a_stalled_session_replays_its_unanswered_audio_to_the_next_one() {
        let (endpoint, mut sockets) = fake_service().await;
        let gemini = provider(endpoint);
        let second = SAMPLE_RATE as usize;
        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        next_json(&mut server).await;
        say(&mut server, json!({"setupComplete": {}})).await;
        let mut session = connecting.await.unwrap().unwrap();
        say(&mut server, json!({"sessionResumptionUpdate": {"resumable": true, "newHandle": "stale"}})).await;
        say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "Hola"}}})).await;
        assert_eq!(session.events.recv().await, Some(partial("Hola", "")), "the service is replying");

        // 1 s, then 3 s of speech with no answer: 4 s of server silence is a stall.
        session.audio.send((Instant::now(), vec![0.5; second])).await.unwrap();
        assert_eq!(audio_samples(&mut server).await, second);
        session.audio.send((Instant::now(), vec![0.5; 3 * second])).await.unwrap();
        assert_eq!(finals(&[session.events.recv().await.unwrap()]), vec![("Hola", "")], "the open caption is finished first");
        assert!(matches!(session.events.recv().await, Some(ProviderEvent::Warning(w)) if w.contains("stopped responding")));
        assert_eq!(session.events.recv().await, Some(ProviderEvent::Reconnect));

        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        assert_eq!(next_json(&mut server).await["setup"]["sessionResumption"], json!({}), "a stalled session is not resumed");
        say(&mut server, json!({"setupComplete": {}})).await;
        let session = connecting.await.unwrap().unwrap();
        session.audio.send((Instant::now(), vec![0.1; 800])).await.unwrap();
        let sent = [audio_samples(&mut server).await, audio_samples(&mut server).await, audio_samples(&mut server).await];
        assert_eq!(sent, [second, 3 * second, 800], "the unanswered audio, the frame that found the stall, then live audio");
    }

    /// Live, 2026-11-17: fast sports commentary left Live Translate ~30 s behind, and the
    /// late lines kept coming after the video stopped. Past the limit the session restarts
    /// fresh: not resumed, and the backlog is not replayed.
    #[tokio::test]
    async fn a_translation_far_behind_its_audio_restarts_without_the_backlog() {
        let (endpoint, mut sockets) = fake_service().await;
        let gemini = provider(endpoint);
        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        next_json(&mut server).await;
        say(&mut server, json!({"setupComplete": {}})).await;
        let mut session = connecting.await.unwrap().unwrap();
        say(&mut server, json!({"sessionResumptionUpdate": {"resumable": true, "newHandle": "behind"}})).await;

        // The source finishes a sentence right after its audio; its translation arrives 20 s of audio later.
        let t0 = Instant::now();
        session.audio.send((t0, vec![0.0; 800])).await.unwrap();
        audio_samples(&mut server).await;
        say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "Uno. Dos"}}})).await;
        assert_eq!(session.events.recv().await, Some(partial("Uno. Dos", "")));
        session.audio.send((t0 + Duration::from_secs(20), vec![0.0; 800])).await.unwrap();
        audio_samples(&mut server).await;
        say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "One. Two"}}})).await;

        let mut events = Vec::new();
        while let Ok(Some(event)) = timeout(Duration::from_secs(2), session.events.recv()).await {
            let done = event == ProviderEvent::Reconnect;
            events.push(event);
            if done {
                break;
            }
        }
        assert_eq!(finals(&events), vec![("Uno.", "One."), ("Dos", "Two")], "the long caption splits, then the open rest is finished");
        assert!(events.iter().any(|e| matches!(e, ProviderEvent::Warning(w) if w.contains("behind"))), "{events:?}");
        assert_eq!(events.last(), Some(&ProviderEvent::Reconnect));

        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        assert_eq!(next_json(&mut server).await["setup"]["sessionResumption"], json!({}), "a session that fell behind is not resumed");
        say(&mut server, json!({"setupComplete": {}})).await;
        let session = connecting.await.unwrap().unwrap();
        session.audio.send((Instant::now(), vec![0.1; 800])).await.unwrap();
        assert_eq!(audio_samples(&mut server).await, 800, "live audio first: the backlog is not replayed");
    }

    /// A wss:// connection must reach the TLS handshake. Without a crypto provider it panics first.
    #[tokio::test]
    async fn tls_connections_have_a_crypto_provider() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            drop(tcp); // not a TLS server: the handshake fails
        });
        let result = tokio::spawn(tokio_tungstenite::connect_async(format!("wss://{address}/live"))).await;
        assert!(matches!(result, Ok(Err(_))), "expected a TLS error, not a panic");
    }

    /// Live, 2026-11-13: Gemini's own detection lost "programa" and "los"; marks from the core kept every word.
    #[test]
    fn transcribe_live_marks_speech_with_preroll_and_ends_after_quiet() {
        let marks = |activity: &mut Activity, level: f32, ms: usize| -> Vec<String> {
            activity.plan((Instant::now(), vec![level; ms * SAMPLE_RATE as usize / 1000])).into_iter().map(|m| match m {
                Mark::Start { .. } => ACTIVITY_START.to_owned(),
                Mark::End { .. } => ACTIVITY_END.to_owned(),
                Mark::Audio((_, a)) => format!("{}ms", a.len() * 1000 / SAMPLE_RATE as usize),
                Mark::PauseReached => "pause".to_owned(),
            }).collect()
        };
        let mut activity = Activity::default();
        assert!(marks(&mut activity, 0.0, 200).is_empty(), "quiet audio is held back");
        assert_eq!(marks(&mut activity, 0.0, 200), ["200ms"], "only the last 300 ms is held");
        assert_eq!(marks(&mut activity, 0.1, 50), [ACTIVITY_START, "200ms", "50ms"], "the held audio opens the activity");
        assert_eq!(marks(&mut activity, 0.0, 650), ["650ms"], "a pause shorter than 700 ms keeps it open");
        assert_eq!(marks(&mut activity, 0.0, 50), ["50ms", ACTIVITY_END]);
        assert!(activity.close().is_none(), "nothing open, nothing to end");

        marks(&mut activity, 0.1, 50);
        for _ in 0..20 {
            marks(&mut activity, 0.1, 1000);
        }
        assert_eq!(marks(&mut activity, 0.0, 50), ["50ms", ACTIVITY_END], "after 20 s the next quiet frame ends it");
        assert_eq!(marks(&mut activity, 0.1, 50), [ACTIVITY_START, "50ms"]);
        for _ in 0..29 {
            marks(&mut activity, 0.1, 1000);
        }
        assert_eq!(marks(&mut activity, 0.1, 1000), ["1000ms", ACTIVITY_END], "30 s ends it even without quiet");
        assert_eq!(marks(&mut activity, 0.1, 50), [ACTIVITY_START, "50ms"], "the next frame starts a new one, so no audio falls between");
        assert!(activity.close().is_some(), "Stop ends the open activity");
    }

    #[tokio::test]
    async fn transcribe_live_turns_off_gemini_detection_and_stop_ends_the_activity() {
        let (endpoint, mut sockets) = fake_service().await;
        let config = EngineConfig::new("es", None, Secret::new("secret-key"));
        let gemini = Arc::new(GeminiLive { endpoint, ..live(&config, "") });
        let connecting = tokio::spawn(async move { gemini.connect().await });
        let mut server = sockets.recv().await.unwrap();
        let setup = next_json(&mut server).await;
        assert_eq!(setup["setup"]["realtimeInputConfig"], json!({"automaticActivityDetection": {"disabled": true}}));
        say(&mut server, json!({"setupComplete": {}})).await;
        let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();
        audio.send((Instant::now(), vec![0.1; 800])).await.unwrap();
        assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityStart": {}}}));
        assert_eq!(audio_samples(&mut server).await, 800);
        say(&mut server, json!({"serverContent": {"interimInputTranscription": {"text": "Hola"}}})).await;
        assert_eq!(events.recv().await, Some(partial("Hola", "")));
        drop(audio);
        assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityEnd": {}}}), "no silence and no audioStreamEnd");
        say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "Hola a todos."}}})).await;
        assert_eq!(events.recv().await, Some(partial("Hola a todos.", "")));
        assert_eq!(finals(&[events.recv().await.unwrap()]), vec![("Hola a todos.", "")], "the last words arrive after the end mark");
        assert_eq!(events.recv().await, None);
    }

    #[test]
    fn transcribe_live_waits_for_a_standalone_end_confirmation_without_losing_audio() {
        let mut turn = Turn::new("es", None);
        let frame = |ms| (Instant::now(), vec![0.1; ms * SAMPLE_RATE as usize / 1000]);
        let activity = turn.activity.as_mut().unwrap();
        assert!(matches!(activity.plan(frame(30_000)).last(), Some(Mark::End { reason: ActivityEnd::Length, .. })));
        assert!(activity.plan(frame(100)).is_empty());
        assert!(activity.released().is_empty(), "speech must wait for confirmation");
        on_server(&json!({"voiceActivity": {"type": "ACTIVITY_END"}}), &mut turn, &Mutex::new(None));
        let held = turn.activity.as_mut().unwrap().released();
        assert!(matches!(held.first(), Some(Mark::Start { .. })));
        assert!(matches!(held.get(1), Some(Mark::Audio((_, samples))) if samples.len() == 1600));
        assert!(turn.activity.as_mut().unwrap().released().is_empty(), "held audio is sent only once");
    }

    #[test]
    fn transcribe_live_bounds_the_confirmation_wait_and_ignores_a_late_confirmation() {
        let mut activity = Activity::confirmed();
        activity.plan((Instant::now(), vec![0.1; 30 * SAMPLE_RATE as usize]));
        for _ in 0..39 {
            assert!(activity.plan((Instant::now(), vec![0.2; 800])).is_empty());
        }
        let released = activity.plan((Instant::now(), vec![0.2; 800]));
        assert!(matches!(released.first(), Some(Mark::Start { .. })));
        let sent: usize = released.iter().filter_map(|mark| match mark { Mark::Audio((_, samples)) => Some(samples.len()), _ => None }).sum();
        assert_eq!(sent, 2 * SAMPLE_RATE as usize, "the timeout keeps every held frame");
        activity.end_confirmed();
        assert!(matches!(activity.plan((Instant::now(), vec![0.2; 800])).as_slice(), [Mark::Audio(_)]), "a late confirmation must not start a third activity");
    }

    #[test]
    fn transcribe_live_final_corrections_do_not_repeat_committed_words_or_keep_a_retracted_tail() {
        for (final_text, expected) in [("We saw the goalkeeper. Then he dives.", vec![("Then he dives.", "")]), ("We saw the keeper.", vec![])] {
            let mut turn = Turn::new("en", None);
            let t0 = Instant::now();
            turn.on_audio(t0, 2 * SAMPLE_RATE as usize);
            turn.on_content(&json!({"interimInputTranscription": {"text": "We saw the keeper. Extra words"}}));
            assert_eq!(finals(&turn.on_audio(t0 + Duration::from_secs(2), 3 * SAMPLE_RATE as usize)), [("We saw the keeper.", "")]);
            let final_events = turn.on_content(&json!({"inputTranscription": {"text": final_text}}));
            assert_eq!(finals(&final_events), expected);
        }
    }

    #[tokio::test]
    async fn transcribe_live_stop_keeps_speech_buffered_after_a_length_cut() {
        timeout(Duration::from_secs(2), async {
            let (endpoint, mut sockets) = fake_service().await;
            let config = EngineConfig::new("es", None, Secret::new("secret-key"));
            let gemini = Arc::new(GeminiLive { endpoint, ..live(&config, "") });
            let connecting = tokio::spawn(async move { gemini.connect().await });
            let mut server = sockets.recv().await.unwrap();
            next_json(&mut server).await;
            say(&mut server, json!({"setupComplete": {}})).await;
            let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();
            for index in 0..6 {
                audio.send((Instant::now(), vec![0.1; 5 * SAMPLE_RATE as usize])).await.unwrap();
                if index == 0 {
                    assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityStart": {}}}));
                }
                assert_eq!(audio_samples(&mut server).await, 5 * SAMPLE_RATE as usize);
                say(&mut server, json!({"serverContent": {"interimInputTranscription": {"text": format!("Antes {index}")}}})).await;
                assert_eq!(events.recv().await, Some(partial(&format!("Antes {index}"), "")));
            }
            assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityEnd": {}}}));
            audio.send((Instant::now(), vec![0.2; 800])).await.unwrap();
            drop(audio);
            say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "Antes."}}})).await;
            say(&mut server, json!({"serverContent": {}, "voiceActivity": {"type": "ACTIVITY_END"}})).await;
            assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityStart": {}}}));
            assert_eq!(audio_samples(&mut server).await, 800, "Stop must send the held speech");
            assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityEnd": {}}}));
            say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "Después."}}})).await;
            say(&mut server, json!({"voiceActivity": {"type": "ACTIVITY_END"}})).await;
            let mut seen = Vec::new();
            while let Some(event) = events.recv().await { seen.push(event); }
            assert_eq!(finals(&seen), [("Antes.", ""), ("Después.", "")]);
        }).await.expect("Stop did not finish the buffered activity");
    }

    #[tokio::test]
    async fn stop_waits_for_the_last_words_of_the_open_caption() {
        let (endpoint, mut sockets) = fake_service().await;
        let gemini = provider(endpoint);
        let connecting = tokio::spawn(async move { gemini.connect().await });
        let mut server = sockets.recv().await.unwrap();
        next_json(&mut server).await;
        say(&mut server, json!({"setupComplete": {}})).await;
        let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();
        say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "Hello"}}})).await;
        assert_eq!(events.recv().await, Some(partial("", "Hello")));
        drop(audio);
        assert_eq!(audio_samples(&mut server).await, 800 * SAMPLE_RATE as usize / 1000, "silence lets the voice detection end the speech");
        assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"audioStreamEnd": true}}));
        say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "there"}}})).await;
        assert_eq!(events.recv().await, Some(partial("", "Hello there")));
        assert_eq!(finals(&[events.recv().await.unwrap()]), vec![("", "Hello there")], "words after Stop join the caption");
        assert_eq!(events.recv().await, None);
    }

    #[tokio::test]
    async fn an_end_marker_ends_the_audio_stream_and_the_connection_takes_more_audio() {
        let (endpoint, mut sockets) = fake_service().await;
        let gemini = provider(endpoint);
        let connecting = tokio::spawn({
            let gemini = gemini.clone();
            async move { gemini.connect().await }
        });
        let mut server = sockets.recv().await.unwrap();
        next_json(&mut server).await;
        say(&mut server, json!({"setupComplete": {}})).await;
        let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();
        let end = json!({"realtimeInput": {"audioStreamEnd": true}});
        let silence = 800 * SAMPLE_RATE as usize / 1000;

        audio.send((Instant::now(), vec![0.1; 1_000])).await.unwrap();
        assert_eq!(audio_samples(&mut server).await, 1_000);
        say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "Hello"}}})).await;
        assert_eq!(events.recv().await, Some(partial("", "Hello")));
        audio.send((Instant::now(), Vec::new())).await.unwrap();
        assert_eq!(audio_samples(&mut server).await, silence, "an open caption gets the silence first");
        assert_eq!(next_json(&mut server).await, end);
        say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "there"}, "turnComplete": true}})).await;
        assert_eq!(events.recv().await, Some(partial("", "Hello there")));
        assert_eq!(finals(&[events.recv().await.unwrap()]), vec![("", "Hello there")]);

        audio.send((Instant::now(), Vec::new())).await.unwrap();
        assert_eq!(next_json(&mut server).await, end, "no open caption: only the end of the stream");
        audio.send((Instant::now(), vec![0.1; 700])).await.unwrap();
        assert_eq!(audio_samples(&mut server).await, 700, "audio resumes on the same connection");
        assert!(events.try_recv().is_err(), "no reconnect");
        // The server can read a frame before the session counts it.
        let counted = timeout(Duration::from_secs(1), async {
            while gemini.sent_samples().load(Ordering::Relaxed) != (1_000 + silence + 700) as u64 {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        });
        assert!(counted.await.is_ok(), "audio and injected silence are counted: {}", gemini.sent_samples().load(Ordering::Relaxed));
    }

    #[tokio::test]
    async fn transcribe_live_rejects_a_language_it_does_not_list() {
        let config = EngineConfig::new("ak", None, Secret::new("k"));
        assert!(matches!(GeminiLive::new(&config).connect().await, Err(ProviderError::Rejected(m)) if m.contains("\"ak\"")));
        assert!(transcribe_live_supports("pt-BR") && transcribe_live_supports("auto") && !transcribe_live_supports("EU"));
    }

    #[tokio::test]
    async fn stop_finishes_the_open_caption_and_lost_sockets_are_reported() {
        let (endpoint, mut sockets) = fake_service().await;
        let gemini = provider(endpoint);
        for stop in [true, false] {
            let connecting = tokio::spawn({
                let gemini = gemini.clone();
                async move { gemini.connect().await }
            });
            let mut server = sockets.recv().await.unwrap();
            next_json(&mut server).await;
            say(&mut server, json!({"setupComplete": {}})).await;
            let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();
            say(&mut server, json!({"serverContent": {"outputTranscription": {"text": "Hello there"}}})).await;
            assert_eq!(events.recv().await, Some(partial("", "Hello there")));
            if stop {
                drop(audio);
            } else {
                server.close(Some(CloseFrame { code: CloseCode::Error, reason: "overloaded".into() })).await.unwrap();
            }
            let done = events.recv().await.unwrap();
            assert_eq!(finals(std::slice::from_ref(&done)), vec![("", "Hello there")]);
            let closed = events.recv().await;
            assert_eq!(closed, if stop { None } else { Some(ProviderEvent::Closed(Some("1011 overloaded".into()))) });
        }
    }

    #[test]
    fn activity_replays_held_speech_silence_speech_and_respects_prefix_padding() {
        let mut activity = Activity::confirmed();
        let t0 = Instant::now();
        let frame = |offset_ms: u64, level: f32, ms: usize| (t0 + Duration::from_millis(offset_ms), vec![level; ms * SAMPLE_RATE as usize / 1000]);
        assert!(matches!(activity.plan(frame(0, 0.2, 30_000)).last(), Some(Mark::End { reason: ActivityEnd::Length, .. })));
        // While waiting for ACK: speech #1 (200 ms), 700 ms silence, speech #2 (100 ms).
        assert!(activity.plan(frame(30_000, 0.2, 200)).is_empty());
        assert!(activity.plan(frame(30_200, 0.0, 700)).is_empty());
        assert!(activity.plan(frame(30_900, 0.2, 100)).is_empty());

        activity.end_confirmed();
        let first = activity.released();
        assert!(matches!(first.first(), Some(Mark::Start { at }) if *at == t0 + Duration::from_millis(30_000)));
        assert!(matches!(
            first.last(),
            Some(Mark::End { reason: ActivityEnd::Pause, span })
                if span.start == t0 + Duration::from_millis(30_000) && span.end == t0 + Duration::from_millis(30_200)
        ), "700 ms silence inside held frames ends activity #2 and holds speech #2");
        assert!(activity.has_held_speech());

        // Second ACK releases speech #2 into activity #3.
        activity.end_confirmed();
        let second = activity.released();
        assert!(matches!(second.first(), Some(Mark::Start { at }) if *at == t0 + Duration::from_millis(30_900)));
        assert_eq!(second.iter().filter(|m| matches!(m, Mark::Audio(_))).count(), 1);

        // Excess quiet held before speech is trimmed to PREFIX_PADDING_MS upon confirmation.
        let mut trimmed = Activity::confirmed();
        trimmed.plan(frame(0, 0.2, 30_000));
        assert!(trimmed.plan(frame(30_000, 0.0, 200)).is_empty());
        assert!(trimmed.plan(frame(30_200, 0.0, 200)).is_empty());
        assert!(trimmed.plan(frame(30_400, 0.0, 300)).iter().any(|m| matches!(m, Mark::PauseReached)));
        assert!(trimmed.plan(frame(30_700, 0.2, 100)).is_empty());
        trimmed.end_confirmed();
        let out = trimmed.released();
        let start_pos = out.iter().position(|m| matches!(m, Mark::Start { .. })).expect("activity starts");
        let preroll_ms: usize = out[start_pos + 1..]
            .iter()
            .filter_map(|m| match m { Mark::Audio((_, s)) => Some(s.len() * 1000 / SAMPLE_RATE as usize), _ => None })
            .sum();
        assert_eq!(preroll_ms, 400, "at most 300 ms quiet preroll plus 100 ms speech inside the activity");
    }

    #[test]
    fn transcribe_live_carries_incomplete_sentence_across_forced_length_cut_with_real_timing() {
        let mut turn = Turn::new("en", None);
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let drive = |turn: &mut Turn, marks: Vec<Mark>| -> Vec<ProviderEvent> {
            let mut out = Vec::new();
            for mark in marks {
                match mark {
                    Mark::Start { at } => turn.on_activity_start(at),
                    Mark::End { reason, span } => out.extend(turn.on_activity_end(reason, span)),
                    Mark::Audio((ts, samples)) => out.extend(turn.on_audio(ts, samples.len())),
                    Mark::PauseReached => out.extend(turn.on_pause_reached()),
                }
            }
            out
        };

        // Activity 1: 30 s forced length cut, ending mid-sentence after one finished sentence.
        let m = turn.activity.as_mut().unwrap().plan((at(0), vec![0.2; 30 * SAMPLE_RATE as usize]));
        drive(&mut turn, m);
        // Buffered continuation starts immediately during WaitingForEnd (under 2 s confirmation cap).
        assert!(turn.activity.as_mut().unwrap().plan((at(30), vec![0.2; SAMPLE_RATE as usize])).is_empty());

        let end1 = turn.on_content(&json!({"inputTranscription": {"text": "First sentence. He dribbles past"}}));
        assert_eq!(finals(&end1), [("First sentence.", "")]);
        let ProviderEvent::Final { start, end, .. } = end1[0] else { panic!("{end1:?}") };
        assert_eq!((start, end), (at(0), at(30)));
        assert_eq!(end1.last(), Some(&partial("He dribbles past", "")), "incomplete tail stays open");

        // ACK releases Activity 2, followed by a trailing turnComplete for Activity 1: must not double-close.
        on_server(&json!({"voiceActivity": {"type": "ACTIVITY_END"}}), &mut turn, &Mutex::new(None));
        let held = turn.activity.as_mut().unwrap().released();
        drive(&mut turn, held);
        assert!(turn.on_content(&json!({"turnComplete": true})).is_empty(), "trailing turnComplete for Activity 1 is ignored");

        // Interim of Activity 2 immediately delivers the combined partial, then splits cleanly on sentence end.
        let p2 = turn.on_content(&json!({"interimInputTranscription": {"text": "two defenders"}}));
        assert_eq!(p2, [partial("He dribbles past two defenders", "")]);
        let m = turn.activity.as_mut().unwrap().plan((at(31), vec![0.2; 4 * SAMPLE_RATE as usize]));
        drive(&mut turn, m);
        let split = turn.on_content(&json!({"interimInputTranscription": {"text": "two defenders. What a goal"}}));
        assert_eq!(finals(&split), [("He dribbles past two defenders.", "")]);
        assert_eq!(split.last(), Some(&partial("What a goal", "")));

        // Silence ends Activity 2: committed prefix is stripped from Activity 2's snapshot cleanly.
        let m = turn.activity.as_mut().unwrap().plan((at(35), vec![0.0; 700 * SAMPLE_RATE as usize / 1000]));
        drive(&mut turn, m);
        let end2 = turn.on_content(&json!({"inputTranscription": {"text": "two defenders. What a goal!"}}));
        assert_eq!(finals(&end2), [("What a goal!", "")]);
        let ProviderEvent::Final { end: end2_time, .. } = end2.iter().find(|e| matches!(e, ProviderEvent::Final { .. })).unwrap() else { unreachable!() };
        assert_eq!(*end2_time, at(35), "real speech end excludes trailing 700 ms silence");
    }

    #[test]
    fn transcribe_live_does_not_merge_resumed_speech_after_pause_or_post_cut_silence() {
        let t0 = Instant::now();
        let ms = |n: u64| t0 + Duration::from_millis(n);
        let run_marks = |turn: &mut Turn, marks: Vec<Mark>| -> Vec<ProviderEvent> {
            let mut out = Vec::new();
            for mark in marks {
                match mark {
                    Mark::Start { at } => turn.on_activity_start(at),
                    Mark::End { reason, span } => out.extend(turn.on_activity_end(reason, span)),
                    Mark::Audio((ts, samples)) => out.extend(turn.on_audio(ts, samples.len())),
                    Mark::PauseReached => out.extend(turn.on_pause_reached()),
                }
            }
            out
        };

        // 1. Natural pause without terminal punctuation: finalized immediately with exact speech bounds.
        let mut turn = Turn::new("en", None);
        let m = turn.activity.as_mut().unwrap().plan((ms(0), vec![0.0; 200 * SAMPLE_RATE as usize / 1000]));
        run_marks(&mut turn, m);
        let m = turn.activity.as_mut().unwrap().plan((ms(200), vec![0.2; SAMPLE_RATE as usize]));
        run_marks(&mut turn, m);
        let m = turn.activity.as_mut().unwrap().plan((ms(1_200), vec![0.0; 700 * SAMPLE_RATE as usize / 1000]));
        run_marks(&mut turn, m);
        let done = turn.on_content(&json!({"inputTranscription": {"text": "Hello everyone"}}));
        assert_eq!(finals(&done), [("Hello everyone", "")]);
        let ProviderEvent::Final { start, end, .. } = done.iter().find(|e| matches!(e, ProviderEvent::Final { .. })).unwrap() else { unreachable!() };
        assert_eq!((*start, *end), (ms(200), ms(1_200)), "excludes leading preroll and trailing silence");
        on_server(&json!({"voiceActivity": {"type": "ACTIVITY_END"}}), &mut turn, &Mutex::new(None));
        let m = turn.activity.as_mut().unwrap().plan((ms(5_000), vec![0.2; SAMPLE_RATE as usize]));
        run_marks(&mut turn, m);
        assert_eq!(turn.on_content(&json!({"interimInputTranscription": {"text": "Next topic"}})), [partial("Next topic", "")]);

        // 2. Forced length cut followed by 700 ms silence BEFORE final arrives: upgrades cut to Pause.
        let mut turn = Turn::new("en", None);
        let m = turn.activity.as_mut().unwrap().plan((ms(0), vec![0.2; 30 * SAMPLE_RATE as usize]));
        run_marks(&mut turn, m);
        let m = turn.activity.as_mut().unwrap().plan((ms(30_000), vec![0.0; 700 * SAMPLE_RATE as usize / 1000]));
        assert!(m.iter().any(|mark| matches!(mark, Mark::PauseReached)));
        run_marks(&mut turn, m);
        let done = turn.on_content(&json!({"inputTranscription": {"text": "Trailing thought"}}));
        assert_eq!(finals(&done), [("Trailing thought", "")], "upgraded forced cut finalizes instead of carrying");

        // 3. Forced length cut whose final enters carry, THEN 700 ms silence flushes carry immediately.
        let mut turn = Turn::new("en", None);
        let m = turn.activity.as_mut().unwrap().plan((ms(0), vec![0.2; 30 * SAMPLE_RATE as usize]));
        run_marks(&mut turn, m);
        assert!(finals(&turn.on_content(&json!({"inputTranscription": {"text": "Carried thought"}}))).is_empty());
        on_server(&json!({"voiceActivity": {"type": "ACTIVITY_END"}}), &mut turn, &Mutex::new(None));
        let m = turn.activity.as_mut().unwrap().plan((ms(30_000), vec![0.0; 700 * SAMPLE_RATE as usize / 1000]));
        let flushed = run_marks(&mut turn, m);
        assert_eq!(finals(&flushed), [("Carried thought", "")]);
        let ProviderEvent::Final { start, end, .. } = flushed[0] else { panic!("{flushed:?}") };
        assert_eq!((start, end), (ms(0), ms(30_000)));
    }

    #[test]
    fn transcribe_live_bounds_pending_ends_when_model_sends_no_transcripts() {
        let mut turn = Turn::new("en", None);
        let t0 = Instant::now();
        for i in 0..(MAX_ENDED_ACTIVITIES + 4) as u64 {
            let span = AudioSpan { start: t0 + Duration::from_secs(i), end: t0 + Duration::from_secs(i + 1) };
            turn.on_activity_end(ActivityEnd::Pause, span);
        }
        assert_eq!(turn.ended_activities.len(), MAX_ENDED_ACTIVITIES);
    }

    #[tokio::test]
    async fn transcribe_live_loopback_merges_continuous_sentence_across_length_cut_and_ignores_trailing_turn_complete() {
        timeout(Duration::from_secs(2), async {
            let (endpoint, mut sockets) = fake_service().await;
            let config = EngineConfig::new("en", None, Secret::new("secret-key"));
            let gemini = Arc::new(GeminiLive { endpoint, ..live(&config, "") });
            let connecting = tokio::spawn(async move { gemini.connect().await });
            let mut server = sockets.recv().await.unwrap();
            next_json(&mut server).await;
            say(&mut server, json!({"setupComplete": {}})).await;
            let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();
            let t0 = Instant::now();
            for index in 0..6u64 {
                audio.send((t0 + Duration::from_secs(index * 5), vec![0.1; 5 * SAMPLE_RATE as usize])).await.unwrap();
                if index == 0 {
                    assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityStart": {}}}));
                }
                assert_eq!(audio_samples(&mut server).await, 5 * SAMPLE_RATE as usize);
                let text = format!("He dribbles {index}");
                say(&mut server, json!({"serverContent": {"interimInputTranscription": {"text": text}}})).await;
                assert_eq!(events.recv().await, Some(partial(&text, "")));
            }
            assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityEnd": {}}}));
            // Immediate continuation after the 30 s cut, then Stop.
            audio.send((t0 + Duration::from_secs(30), vec![0.2; 800])).await.unwrap();
            drop(audio);
            say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "He dribbles"}}})).await;
            say(&mut server, json!({"voiceActivity": {"type": "ACTIVITY_END"}})).await;
            say(&mut server, json!({"serverContent": {"turnComplete": true}})).await;
            assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityStart": {}}}));
            assert_eq!(audio_samples(&mut server).await, 800);
            assert_eq!(next_json(&mut server).await, json!({"realtimeInput": {"activityEnd": {}}}));
            say(&mut server, json!({"serverContent": {"inputTranscription": {"text": "and scores."}}})).await;
            let mut seen = Vec::new();
            while let Some(event) = events.recv().await {
                seen.push(event);
            }
            assert_eq!(finals(&seen), [("He dribbles and scores.", "")]);
            let ProviderEvent::Final { start, end, .. } = seen.iter().find(|e| matches!(e, ProviderEvent::Final { .. })).unwrap() else { unreachable!() };
            assert_eq!((*start, *end), (t0, t0 + Duration::from_millis(30_050)));
        })
        .await
        .expect("Stop did not finish merged sentence across length cut");
    }
}
