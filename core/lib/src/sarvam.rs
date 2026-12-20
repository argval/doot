//! Sarvam Realtime speech, with English translation on the socket and other
//! target languages translated through the text API. Finals keep audio order.

use crate::audio::SAMPLE_RATE;
use crate::config::{EngineConfig, Secret};
use crate::context::Learned;
use crate::gemini::{Sink, Ws, json_of};
use crate::provider::{ProviderConnection, ProviderError, ProviderEvent, SendDelays, SpeechProvider, Timed};
use crate::relay;
use data_encoding::BASE64;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::{Instant, interval_at, sleep_until, timeout};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::{HeaderValue, header::AUTHORIZATION};
use tokio_tungstenite::tungstenite::{self, Message};

const ENDPOINT: &str = "wss://api.sarvam.ai/speech-to-text-realtime/ws";
const TRANSLATE_URL: &str = "https://api.sarvam.ai/translate";
/// Sarvam's `keyterms` limits: 50 terms of at most 64 characters, `saaras:v4` only. The list is
/// read when the connection opens and cannot change during it.
pub(crate) const MAX_KEYTERMS: usize = 50;
pub(crate) const MAX_KEYTERM_CHARS: usize = 64;
/// Match the gateway's keepalive before Sarvam's inactivity timeout.
const PING_INTERVAL: Duration = Duration::from_secs(20);
const SETUP_TIMEOUT: Duration = Duration::from_secs(8);
const SEND_TIMEOUT: Duration = Duration::from_secs(10);
/// Stop must not hold the engine open longer than the other providers.
const FLUSH_CAP: Duration = Duration::from_secs(3);
const TRANSLATE_TIMEOUT: Duration = Duration::from_secs(4);
/// Caption text trails its audio; this is the OpenAI provider's estimate.
const CAPTION_LAG: Duration = Duration::from_millis(1_500);
/// Padding ends VAD on pause without ending the reusable session.
const SILENCE_SAMPLES: usize = SAMPLE_RATE as usize * 8 / 10;
/// Bound concurrent text requests if a service sends unusually many finals.
const MAX_TRANSLATIONS: usize = 32;
/// Bound queued immediate events before applying WebSocket read backpressure.
const MAX_IMMEDIATE: usize = 64;
const LANGUAGES: &[&str] = &["en", "hi", "bn", "gu", "kn", "ml", "mr", "or", "pa", "ta", "te", "as", "ur", "ne", "kok", "ks", "sd", "sa", "sat", "mni", "brx", "mai", "doi"];
const MAYURA: &[&str] = &["en", "hi", "bn", "gu", "kn", "ml", "mr", "or", "pa", "ta", "te"];

/// Accept the app's short language codes, including both Odia spellings.
fn short(lang: &str) -> &str {
    let lang = lang.split(['-', '_']).next().unwrap_or(lang);
    if lang == "od" { "or" } else { lang }
}

/// Whether Realtime can recognize this source language.
pub fn speech_supports(lang: &str) -> bool {
    lang == "auto" || LANGUAGES.contains(&short(lang))
}

/// Whether speech can be translated to this explicit target language.
pub fn translation_supports(src: &str, dst: &str) -> bool {
    speech_supports(src) && dst != "auto" && LANGUAGES.contains(&short(dst))
}

fn speech_code(lang: &str) -> String {
    if lang == "auto" { lang.into() } else { format!("{}-IN", short(lang)) }
}

fn text_code(lang: &str) -> String {
    if short(lang) == "or" { "od-IN".into() } else { speech_code(lang) }
}

#[derive(Clone)]
enum Route {
    Transcribe,
    English,
    Cascade(String),
}

/// A reusable provider. Prompt changes reach both current and future sessions.
#[derive(Clone)]
pub struct SarvamRealtime {
    /// The Sarvam key, or the Doot session token in relay mode.
    api_key: Secret,
    endpoint: String,
    translate_url: String,
    /// Relay mode: the token goes in a bearer header, and relay refusals are read.
    relay: bool,
    source: String,
    route: Route,
    model: String,
    prompt: watch::Sender<String>,
    /// The word list for the next connection: the glossary at first, then learned names too.
    terms: Arc<Mutex<Vec<String>>>,
    sent: Arc<AtomicU64>,
    delays: SendDelays,
    client: reqwest::Client,
    /// A permanent error (bad key, model, or setting) from a running session. Later
    /// connects return it as a rejection, so the engine stops instead of retrying.
    rejected: Arc<Mutex<Option<String>>>,
}

impl SarvamRealtime {
    pub fn new(config: &EngineConfig) -> Self {
        let route = match config.dst_lang.as_deref() {
            None => Route::Transcribe,
            Some(target) if short(target) == short(&config.src_lang) => Route::Transcribe,
            Some(target) if short(target) == "en" => Route::English,
            Some(target) => Route::Cascade(target.into()),
        };
        let prompt = Learned::default().speech_bias(&config.context_hint, &config.glossary);
        let terms = Learned::default().keyterms(&config.glossary, MAX_KEYTERMS, MAX_KEYTERM_CHARS);
        Self {
            api_key: config.api_key.clone(),
            endpoint: config.relay.as_deref().map_or_else(|| ENDPOINT.into(), |base| relay::url(base, "/v1/live/sarvam")),
            translate_url: config.relay.as_deref().map_or_else(|| TRANSLATE_URL.into(), |base| relay::url(base, "/v1/text/sarvam/translate")),
            relay: config.relay.is_some(),
            source: config.src_lang.clone(),
            route,
            model: config.model.clone().unwrap_or_else(|| "saaras:v4".into()),
            prompt: watch::channel(prompt).0,
            terms: Arc::new(Mutex::new(terms)),
            sent: Arc::default(),
            delays: SendDelays::default(),
            client: crate::http::client(),
            rejected: Arc::default(),
        }
    }

    /// Point both transports at local test servers.
    #[cfg(test)]
    pub(crate) fn with_endpoints(mut self, endpoint: String, translate_url: String) -> Self {
        self.endpoint = endpoint;
        self.translate_url = translate_url;
        self
    }

    fn url(&self, prompt: &str) -> Result<reqwest::Url, ProviderError> {
        let mut url = reqwest::Url::parse(&self.endpoint).map_err(|e| ProviderError::Rejected(e.to_string()))?;
        url.query_pairs_mut().extend_pairs([
            ("language_code", speech_code(&self.source).as_str()),
            ("model", &self.model),
            ("mode", if matches!(self.route, Route::English) { "translate" } else { "transcribe" }),
            ("stream_type", "balanced"),
            ("endpointing", "vad"),
            ("encoding", "linear16"),
            ("sample_rate", "16000"),
            ("threshold", "0.3"),
            ("silence_duration_ms", "500"),
            ("min_speech_duration_ms", "250"),
            ("prefix_padding_ms", "300"),
        ]);
        if !prompt.is_empty() {
            url.query_pairs_mut().append_pair("prompt", prompt);
        }
        let terms = self.terms.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if !terms.is_empty() && self.model.starts_with("saaras:v4") {
            url.query_pairs_mut().append_pair("keyterms", &serde_json::to_string(&terms).unwrap_or_default());
        }
        Ok(url)
    }

    async fn open(&self) -> Result<ProviderConnection, ProviderError> {
        if let Some(reason) = self.rejected.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            return Err(ProviderError::Rejected(reason));
        }
        if !speech_supports(&self.source) {
            return Err(ProviderError::Rejected(format!("Sarvam does not support source language {:?}", self.source)));
        }
        if let Route::Cascade(target) = &self.route
            && !translation_supports(&self.source, target)
        {
            return Err(ProviderError::Rejected(format!("Sarvam does not support target language {target:?}")));
        }
        let mut prompt = self.prompt.subscribe();
        let initial_prompt = prompt.borrow_and_update().clone();
        let mut request = self.url(&initial_prompt)?.as_str().into_client_request().map_err(|e| ProviderError::Rejected(redact(&self.api_key, e)))?;
        if self.relay {
            request.headers_mut().insert(AUTHORIZATION, relay::bearer(&self.api_key)?);
        } else {
            let mut auth = HeaderValue::from_str(self.api_key.expose()).map_err(|_| ProviderError::Rejected("the Sarvam key contains characters a header cannot hold".into()))?;
            auth.set_sensitive(true);
            request.headers_mut().insert("api-subscription-key", auth);
        }
        let setup = async {
            let (mut ws, _) = tokio_tungstenite::connect_async(request).await.map_err(|e| self.handshake_error(e))?;
            loop {
                match ws.next().await {
                    Some(Ok(Message::Close(frame))) => {
                        if let Some(refusal) = relay::closed(self.relay, frame.as_ref()) {
                            return Err(refusal);
                        }
                        let (code, reason) = frame.map_or((0, "closed during setup".into()), |f| (u16::from(f.code), f.reason.to_string()));
                        let reason = redact(&self.api_key, format!("{code} {reason}"));
                        return Err(if code == 4000 || (code == 1003 && auth_error(&reason)) { ProviderError::Rejected(reason) } else { ProviderError::Connect(reason) });
                    }
                    Some(Ok(message)) => {
                        if let Some(message) = json_of(&message) {
                            match message["event"].as_str() {
                                Some("session.begin") => return Ok(ws),
                                Some("error") => {
                                    let reason = redact(&self.api_key, error_text(&message));
                                    return Err(if rejected_error(&message) { ProviderError::Rejected(reason) } else { ProviderError::Connect(reason) });
                                }
                                _ => {}
                            }
                        }
                    }
                    Some(Err(e)) => return Err(ProviderError::Connect(redact(&self.api_key, e))),
                    None => return Err(ProviderError::Connect("closed during setup".into())),
                }
            }
        };
        let ws = timeout(SETUP_TIMEOUT, setup).await.map_err(|_| ProviderError::Connect("Sarvam setup timed out".into()))??;
        tracing::debug!(model = %self.model, source = %self.source, "Sarvam session ready");
        let (audio, audio_rx) = mpsc::channel(64);
        let (event_tx, events) = mpsc::channel(32);
        let session = Session {
            source: self.source.clone(),
            route: self.route.clone(),
            sent: self.sent.clone(),
            delays: self.delays.clone(),
            last_audio: None,
            turns: BTreeMap::new(),
            next_idx: 0,
            finalized: None,
            immediate: VecDeque::new(),
            translations: VecDeque::new(),
            translator: self.translator(),
            rejected: self.rejected.clone(),
        };
        tokio::spawn(run_session(ws, audio_rx, event_tx, prompt, session));
        Ok(ProviderConnection { audio, events })
    }

    fn translator(&self) -> Translator {
        Translator { client: self.client.clone(), url: self.translate_url.clone(), key: self.api_key.clone(), relay: self.relay }
    }

    /// In relay mode the relay's refusal code decides; otherwise the Sarvam status does.
    fn handshake_error(&self, error: tungstenite::Error) -> ProviderError {
        match relay::refused(&error) {
            Some(refusal) if self.relay => refusal,
            _ => handshake_error(&self.api_key, error),
        }
    }
}

impl SpeechProvider for SarvamRealtime {
    async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
        self.open().await
    }
    fn send_delays(&self) -> SendDelays {
        self.delays.clone()
    }

    fn sent_samples(&self) -> Arc<AtomicU64> {
        self.sent.clone()
    }

    /// The running session sends it as `config.update`; Sarvam uses it from the next utterance.
    fn set_prompt(&self, prompt: String) {
        self.prompt.send_replace(prompt);
    }

    fn set_terms(&self, terms: Vec<String>) {
        *self.terms.lock().unwrap_or_else(|e| e.into_inner()) = terms;
    }
}

fn redact(key: &Secret, text: impl ToString) -> String {
    if key.expose().is_empty() { text.to_string() } else { text.to_string().replace(key.expose(), "***") }
}

fn auth_error(reason: &str) -> bool {
    let reason = reason.to_lowercase();
    ["key", "auth", "unauthorized", "forbidden", "credential", "401", "403"].iter().any(|word| reason.contains(word))
}

fn rejected_error(message: &Value) -> bool {
    message["is_fatal"] == true && matches!(message["status_code"].as_u64(), Some(400 | 401 | 403))
}

fn error_text(message: &Value) -> &str {
    message["message"].as_str().or_else(|| message["code"].as_str()).unwrap_or("Sarvam returned an error")
}

fn handshake_error(key: &Secret, error: tungstenite::Error) -> ProviderError {
    if let tungstenite::Error::Http(response) = &error
        && matches!(response.status().as_u16(), 400 | 401 | 403 | 404)
    {
        return ProviderError::Rejected(format!("Sarvam HTTP {}: check the key, model and language settings", response.status().as_u16()));
    }
    ProviderError::Connect(redact(key, error))
}

#[derive(Clone)]
struct Translator {
    client: reqwest::Client,
    url: String,
    key: Secret,
    /// Relay mode: `key` is the session token and goes in a bearer header, and relay close
    /// codes end the session with `Failed`.
    relay: bool,
}

impl Translator {
    /// One deadline includes the primary request and the model fallback.
    async fn translate(&self, text: &str, src: &str, dst: &str) -> Result<String, String> {
        let call = async {
            if src == "auto" || !translation_supports(src, dst) {
                return Err("Sarvam translation needs a supported detected source language".into());
            }
            let mayura = MAYURA.contains(&short(src)) && MAYURA.contains(&short(dst));
            let models: &[&str] = if mayura { &["mayura:v1", "sarvam-translate:v1"] } else { &["sarvam-translate:v1"] };
            'models: for model in models {
                let primary = *model == "mayura:v1";
                let mut parts = Vec::new();
                for chunk in chunks(text, if primary { 1000 } else { 2000 }) {
                    match self.request(&chunk, src, dst, model).await? {
                        Some(part) => parts.push(part),
                        None => continue 'models,
                    }
                }
                return Ok(parts.join(" "));
            }
            Err("Sarvam translation failed".into())
        };
        timeout(TRANSLATE_TIMEOUT, call).await.unwrap_or_else(|_| Err("Sarvam translation timed out".into()))
    }
}

impl Translator {
    /// One `/translate` call. `None` means Mayura refused the pair or input (HTTP 400/422)
    /// and the caller falls back to sarvam-translate.
    async fn request(&self, input: &str, src: &str, dst: &str, model: &str) -> Result<Option<String>, String> {
        let primary = model == "mayura:v1";
        let mut body = json!({"input": input, "source_language_code": text_code(src), "target_language_code": text_code(dst), "model": model,
            "mode": if primary { "modern-colloquial" } else { "formal" }});
        if primary {
            body["output_script"] = json!("fully-native");
        }
        let request = self.client.post(&self.url);
        let request = if self.relay { request.bearer_auth(self.key.expose()) } else { request.header("api-subscription-key", self.key.expose()) };
        let response = request.json(&body).send().await.map_err(|e| redact(&self.key, e))?;
        let status = response.status().as_u16();
        if primary && matches!(status, 400 | 422) {
            return Ok(None);
        }
        if status == 429 {
            return Err("Sarvam translation rate limit reached (HTTP 429)".into());
        }
        if !response.status().is_success() {
            return Err(format!("Sarvam translation failed (HTTP {status})"));
        }
        let body: Value = response.json().await.map_err(|e| redact(&self.key, e))?;
        body["translated_text"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| Some(s.to_owned()))
            .ok_or_else(|| "Sarvam translation returned an empty or invalid response".into())
    }
}

/// Splits text into pieces of at most `limit` characters, at a space when there is one,
/// so a long line is translated whole.
fn chunks(text: &str, limit: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = text.trim();
    while rest.chars().count() > limit {
        let cut = rest.char_indices().nth(limit).map_or(rest.len(), |(at, _)| at);
        let at = rest[..cut].rfind(char::is_whitespace).filter(|&at| at > 0).unwrap_or(cut);
        out.push(rest[..at].trim_end().to_owned());
        rest = rest[at..].trim_start();
    }
    if !rest.is_empty() {
        out.push(rest.to_owned());
    }
    out
}

struct Turn {
    text: String,
    start: Instant,
    end: Option<Instant>,
}

#[derive(Clone)]
struct FinalText {
    source: String,
    translation: String,
    start: Instant,
    end: Instant,
}

impl FinalText {
    fn event(self) -> ProviderEvent {
        ProviderEvent::Final { source: self.source, translation: self.translation, start: self.start, end: self.end }
    }
}

struct PendingTranslation {
    task: JoinHandle<Result<String, String>>,
}

impl Drop for PendingTranslation {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct Session {
    source: String,
    route: Route,
    sent: Arc<AtomicU64>,
    delays: SendDelays,
    last_audio: Option<Instant>,
    turns: BTreeMap<u64, Turn>,
    next_idx: u64,
    finalized: Option<u64>,
    immediate: VecDeque<ProviderEvent>,
    translations: VecDeque<PendingTranslation>,
    translator: Translator,
    rejected: Arc<Mutex<Option<String>>>,
}

impl Session {
    /// Remembers a permanent error, so the next connect is rejected.
    fn reject(&self, reason: &str) {
        *self.rejected.lock().unwrap_or_else(|e| e.into_inner()) = Some(reason.to_owned());
    }

    fn now(&self) -> Instant {
        let now = self.last_audio.unwrap_or_else(Instant::now);
        now.checked_sub(CAPTION_LAG).unwrap_or(now)
    }

    /// Emits live partials and `TranslationPending` immediately so slow HTTP translations
    /// never block later speech. `TranslationReady` resolves pending lines in FIFO order.
    fn on_message(&mut self, message: &Value) {
        let kind = message["event"].as_str().unwrap_or_default();
        if !matches!(kind, "vad.speech_start" | "vad.speech_end" | "transcript.partial" | "transcript.final") {
            return;
        }
        let idx = message["utterance_idx"].as_u64().unwrap_or(self.next_idx);
        if self.finalized.is_some_and(|last| idx <= last) {
            // ponytail: reported, not reordered; add a reorder buffer if real sessions show this
            if kind == "transcript.final" && self.finalized.is_some_and(|last| idx < last) {
                tracing::warn!(idx, "Sarvam sent a final line after a later one");
                self.immediate.push_back(ProviderEvent::Warning("Sarvam sent a line out of order; it was not shown".into()));
            }
            return;
        }
        let now = self.now();
        let turn = self.turns.entry(idx).or_insert_with(|| Turn { text: String::new(), start: now, end: None });
        match kind {
            "vad.speech_end" => turn.end = Some(now.max(turn.start)),
            "transcript.partial" => {
                let text = message["text"].as_str().unwrap_or_default().trim();
                if !text.is_empty() && text != turn.text {
                    turn.text = text.into();
                    self.immediate.push_back(ProviderEvent::Partial { source: text.into(), translation: String::new() });
                }
            }
            "transcript.final" => {
                let text = message["text"].as_str().unwrap_or_default().trim().to_owned();
                let turn = self.turns.remove(&idx).expect("turn was inserted");
                self.finalized = Some(idx);
                self.next_idx = idx + 1;
                if text.is_empty() && turn.text.is_empty() {
                    return;
                }
                let end = turn.end.unwrap_or(now).max(turn.start);
                let source = if matches!(self.route, Route::English) || text.is_empty() {
                    turn.text
                } else {
                    text.clone()
                };
                let final_text = FinalText { source, translation: if matches!(self.route, Route::English) { text } else { String::new() }, start: turn.start, end };
                if let Route::Cascade(target) = &self.route {
                    if self.translations.len() >= MAX_TRANSLATIONS {
                        self.immediate.push_back(final_text.event());
                        self.immediate.push_back(ProviderEvent::Warning("Sarvam translation backlog is full; showing original speech".into()));
                        return;
                    }
                    let src = if self.source == "auto" { message["language"].as_str().unwrap_or("auto").to_owned() } else { self.source.clone() };
                    if src == "auto" || !translation_supports(&src, target) {
                        self.immediate.push_back(final_text.event());
                        self.immediate.push_back(ProviderEvent::Warning("Sarvam translation needs a supported detected source language".into()));
                        return;
                    }
                    let (translator, target, text) = (self.translator.clone(), target.clone(), final_text.source.clone());
                    self.immediate.push_back(ProviderEvent::TranslationPending { source: final_text.source, start: final_text.start, end: final_text.end });
                    self.translations.push_back(PendingTranslation { task: tokio::spawn(async move { translator.translate(&text, &src, &target).await }) });
                } else {
                    self.immediate.push_back(final_text.event());
                }
            }
            _ => {}
        }
    }

    fn finish_open(&mut self) {
        let now = self.now();
        for (_, turn) in std::mem::take(&mut self.turns) {
            if !turn.text.is_empty() {
                self.immediate.push_back(
                    FinalText { source: turn.text, translation: String::new(), start: turn.start, end: turn.end.unwrap_or(now).max(turn.start) }.event(),
                );
            }
        }
    }
}

/// Awaits the oldest pending translation so `TranslationReady` events stay in FIFO order;
/// spawned requests still run concurrently.
async fn next_translation(translations: &mut VecDeque<PendingTranslation>) -> Vec<ProviderEvent> {
    let result = match translations.front_mut() {
        Some(pending) => (&mut pending.task).await.unwrap_or_else(|e| Err(format!("Sarvam translation task failed: {e}"))),
        None => return std::future::pending().await,
    };
    let _ = translations.pop_front();
    match result {
        Ok(translation) => vec![ProviderEvent::TranslationReady { translation }],
        Err(reason) => vec![ProviderEvent::TranslationReady { translation: String::new() }, ProviderEvent::Warning(reason)],
    }
}

async fn send(sink: &mut Sink, message: Value) -> Result<(), String> {
    timeout(SEND_TIMEOUT, sink.send(Message::Text(message.to_string().into()))).await.map_err(|_| "Sarvam send timed out".to_owned())?.map_err(|e| e.to_string())
}

async fn send_audio(sink: &mut Sink, samples: &[f32], sent: &AtomicU64) -> Result<(), String> {
    let pcm: Vec<u8> = samples.iter().flat_map(|s| ((s.clamp(-1.0, 1.0) * f32::from(i16::MAX)) as i16).to_le_bytes()).collect();
    send(sink, json!({"event": "audio_input", "audio": BASE64.encode(&pcm)})).await?;
    sent.fetch_add(samples.len() as u64, Ordering::Relaxed);
    Ok(())
}

enum Lifecycle {
    Streaming,
    Ending(Instant),
    Draining(Instant),
}

/// Audio, server events, prompt changes and completed translations share one loop.
/// `closed` holds the event that ends the session: `Closed`, or `Failed` for a relay close code.
async fn run_session(ws: Ws, mut audio: mpsc::Receiver<Timed>, events: mpsc::Sender<ProviderEvent>, mut prompt: watch::Receiver<String>, mut session: Session) {
    let (mut sink, mut stream) = ws.split();
    let mut ping = interval_at(Instant::now() + PING_INTERVAL, PING_INTERVAL);
    let mut lifecycle = Lifecycle::Streaming;
    let mut closed = None;
    let mut prompt_open = true;
    loop {
        let deadline = match lifecycle {
            Lifecycle::Streaming => None,
            Lifecycle::Ending(deadline) | Lifecycle::Draining(deadline) => Some(deadline),
        };
        let ended = matches!(lifecycle, Lifecycle::Draining(_));
        if ended && session.immediate.is_empty() && session.translations.is_empty() {
            break;
        }
        let result: Result<(), String> = tokio::select! {
            frame = audio.recv(), if deadline.is_none() => match frame {
                Some((at, samples)) if !samples.is_empty() => {
                    let result = send_audio(&mut sink, &samples, &session.sent).await;
                    if result.is_ok() {
                        session.delays.record(at);
                        let end = at + Duration::from_secs_f64(samples.len() as f64 / f64::from(SAMPLE_RATE));
                        session.last_audio = Some(session.last_audio.map_or(end, |last| last.max(end)));
                    }
                    result
                }
                Some(_) => send_audio(&mut sink, &vec![0.0; SILENCE_SAMPLES], &session.sent).await,
                None => {
                    let deadline = Instant::now() + FLUSH_CAP;
                    lifecycle = Lifecycle::Ending(deadline);
                    timeout(FLUSH_CAP, send(&mut sink, json!({"event": "end"}))).await.unwrap_or_else(|_| Err("Sarvam end timed out".into()))
                }
            },
            message = stream.next(), if !ended && session.immediate.len() < MAX_IMMEDIATE => match message {
                Some(Ok(Message::Close(frame))) => {
                    if let Some(problem) = relay::closed(session.translator.relay, frame.as_ref()) {
                        closed = Some(ProviderEvent::Failed(problem));
                    } else if deadline.is_none() {
                        let reason = frame.map(|f| (u16::from(f.code), redact(&session.translator.key, format!("{} {}", u16::from(f.code), f.reason))));
                        if let Some((code, text)) = &reason && (*code == 4000 || (*code == 1003 && auth_error(text))) {
                            session.reject(text);
                        }
                        closed = Some(ProviderEvent::Closed(reason.map(|(_, text)| text)));
                    }
                    session.finish_open();
                    lifecycle = Lifecycle::Draining(deadline.unwrap_or_else(|| Instant::now() + FLUSH_CAP));
                    Ok(())
                }
                Some(Ok(message)) => {
                    if let Some(message) = json_of(&message) {
                        match message["event"].as_str() {
                            Some("session.end") => {
                                if deadline.is_none() { closed = Some(ProviderEvent::Closed(None)); }
                                session.finish_open();
                                lifecycle = Lifecycle::Draining(deadline.unwrap_or_else(|| Instant::now() + FLUSH_CAP));
                            }
                            Some("error") => {
                                let reason = redact(&session.translator.key, error_text(&message));
                                if rejected_error(&message) { session.reject(&reason); }
                                if message["is_fatal"] == true { closed = Some(ProviderEvent::Closed(Some(reason))); break }
                                session.immediate.push_back(ProviderEvent::Warning(reason));
                            }
                            _ => session.on_message(&message),
                        }
                    }
                    Ok(())
                }
                Some(Err(e)) => Err(e.to_string()),
                None => {
                    if deadline.is_none() { closed = Some(ProviderEvent::Closed(None)); }
                    session.finish_open();
                    lifecycle = Lifecycle::Draining(deadline.unwrap_or_else(|| Instant::now() + FLUSH_CAP));
                    Ok(())
                }
            },
            permit = events.reserve(), if !session.immediate.is_empty() => match permit {
                Ok(permit) => {
                    permit.send(session.immediate.pop_front().expect("guarded"));
                    Ok(())
                }
                Err(_) => return,
            },
            out = next_translation(&mut session.translations), if session.immediate.is_empty() && !session.translations.is_empty() => {
                session.immediate.extend(out);
                Ok(())
            },
            changed = prompt.changed(), if prompt_open && deadline.is_none() => {
                if changed.is_err() { prompt_open = false; Ok(()) } else {
                    let value = prompt.borrow_and_update().clone();
                    send(&mut sink, json!({"event": "config.update", "prompt": value})).await
                }
            },
            _ = ping.tick(), if deadline.is_none() => send(&mut sink, json!({"event": "ping"})).await,
            _ = sleep_until(deadline.unwrap_or_else(Instant::now)), if deadline.is_some() => break,
            _ = events.closed(), if session.immediate.is_empty() => return,
        };
        if let Err(reason) = result {
            closed = Some(ProviderEvent::Closed(Some(redact(&session.translator.key, reason))));
            break;
        }
    }
    session.finish_open();
    while let Some(event) = session.immediate.pop_front() {
        if events.send(event).await.is_err() {
            return;
        }
    }
    let mut warned_unfinished = false;
    while let Some(_pending) = session.translations.pop_front() {
        if events.send(ProviderEvent::TranslationReady { translation: String::new() }).await.is_err() {
            return;
        }
        if !std::mem::replace(&mut warned_unfinished, true)
            && events.send(ProviderEvent::Warning("Sarvam translation did not finish before the connection closed".into())).await.is_err()
        {
            return;
        }
    }
    if let Some(end) = closed {
        let _ = events.send(end).await;
    }
    let _ = timeout(Duration::from_millis(200), sink.close()).await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gemini::tests::{ServerWs, fake_service, next_json, say};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::sync::oneshot;
    use tokio_tungstenite::tungstenite::protocol::{CloseFrame, frame::coding::CloseCode};

    fn provider(endpoint: String, src: &str, dst: Option<&str>, translate_url: String) -> Arc<SarvamRealtime> {
        let mut config = EngineConfig::new(src, dst.map(String::from), Secret::new("secret-key"));
        config.context_hint = "एक नाम & spelling".into();
        config.model = Some("saaras:v4".into());
        Arc::new(SarvamRealtime::new(&config).with_endpoints(endpoint, translate_url))
    }

    #[test]
    fn keyterms_go_in_the_url_from_the_glossary_then_the_newest_list() {
        let keyterms = |sarvam: &SarvamRealtime| sarvam.url("").unwrap().query_pairs().find(|(k, _)| k == "keyterms").map(|(_, v)| v.into_owned());
        let mut config = EngineConfig::new("hi", None, Secret::new("k"));
        assert_eq!(keyterms(&SarvamRealtime::new(&config)), None, "no glossary, no keyterms");
        config.glossary = vec!["Virat Kohli".into(), "Wankhede".into()];
        let sarvam = SarvamRealtime::new(&config);
        assert_eq!(keyterms(&sarvam).as_deref(), Some(r#"["Virat Kohli","Wankhede"]"#));
        sarvam.set_terms(vec!["Rohit Sharma".into()]);
        assert_eq!(keyterms(&sarvam).as_deref(), Some(r#"["Rohit Sharma"]"#), "the next connection gets the new list");
        config.model = Some("saarika:v2.5".into());
        assert_eq!(keyterms(&SarvamRealtime::new(&config)), None, "only saaras:v4 takes keyterms");
    }

    async fn connect(provider: Arc<SarvamRealtime>, sockets: &mut mpsc::Receiver<ServerWs>) -> (ProviderConnection, ServerWs) {
        let connecting = tokio::spawn(async move { provider.connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"event": "session.begin", "config": {}})).await;
        (connecting.await.unwrap().unwrap(), server)
    }

    async fn event(events: &mut mpsc::Receiver<ProviderEvent>) -> ProviderEvent {
        timeout(Duration::from_secs(2), events.recv()).await.expect("event deadline").expect("event stream closed")
    }

    fn assert_final(event: ProviderEvent, source: &str, translation: &str) {
        match event {
            ProviderEvent::Final { source: actual, translation: translated, start, end } => {
                assert_eq!((actual.as_str(), translated.as_str()), (source, translation));
                assert!(end >= start);
            }
            other => panic!("expected final, got {other:?}"),
        }
    }

    fn assert_pending(event: ProviderEvent, source: &str) {
        match event {
            ProviderEvent::TranslationPending { source: actual, start, end } => {
                assert_eq!(actual.as_str(), source);
                assert!(end >= start);
            }
            other => panic!("expected translation pending, got {other:?}"),
        }
    }

    struct HttpCall {
        body: Value,
        auth: String,
        reply: oneshot::Sender<(u16, Value)>,
    }

    /// Each accepted HTTP request can be answered independently, including out of order.
    async fn http_service() -> (String, mpsc::Receiver<HttpCall>) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/translate", listener.local_addr().unwrap());
        let (tx, rx) = mpsc::channel::<HttpCall>(8);
        tokio::spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                let tx = tx.clone();
                tokio::spawn(async move {
                    let mut bytes = Vec::new();
                    let (header_end, length, auth) = loop {
                        let mut buf = [0; 4096];
                        let n = socket.read(&mut buf).await.unwrap();
                        if n == 0 {
                            return;
                        }
                        bytes.extend_from_slice(&buf[..n]);
                        if let Some(at) = bytes.windows(4).position(|s| s == b"\r\n\r\n") {
                            let headers = String::from_utf8_lossy(&bytes[..at]).to_lowercase();
                            assert!(headers.starts_with("post /translate http/1.1"));
                            let length: usize = headers.lines().find_map(|s| s.strip_prefix("content-length: ")).unwrap().parse().unwrap();
                            let auth = headers.lines().find_map(|s| s.strip_prefix("api-subscription-key: ")).unwrap().to_owned();
                            break (at + 4, length, auth);
                        }
                    };
                    while bytes.len() < header_end + length {
                        let mut buf = [0; 4096];
                        let n = socket.read(&mut buf).await.unwrap();
                        if n == 0 {
                            return;
                        }
                        bytes.extend_from_slice(&buf[..n]);
                    }
                    let body = serde_json::from_slice(&bytes[header_end..header_end + length]).unwrap();
                    let (reply, response) = oneshot::channel();
                    if tx.send(HttpCall { body, auth, reply }).await.is_err() {
                        return;
                    }
                    let Ok((status, body)) = response.await else { return };
                    let body = body.to_string();
                    let response = format!("HTTP/1.1 {status} Test\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                    let _ = socket.write_all(response.as_bytes()).await;
                });
            }
        });
        (url, rx)
    }

    async fn call(calls: &mut mpsc::Receiver<HttpCall>) -> HttpCall {
        timeout(Duration::from_secs(2), calls.recv()).await.expect("HTTP deadline").unwrap()
    }

    #[tokio::test]
    #[expect(clippy::result_large_err, reason = "tungstenite fixes the handshake callback's error type")]
    async fn route_queries_and_auth_reach_the_server() {
        for (src, dst, mode) in [("hi", None, "transcribe"), ("hi", Some("hi"), "transcribe"), ("hi", Some("en"), "translate"), ("or", Some("ta"), "transcribe")] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let endpoint = format!("ws://{}/live", listener.local_addr().unwrap());
            let sarvam = provider(endpoint, src, dst, String::new());
            let expected_language = speech_code(src);
            let server = tokio::spawn(async move {
                let (socket, _) = listener.accept().await.unwrap();
                let mut ws = tokio_tungstenite::accept_hdr_async(socket, |request: &tungstenite::handshake::server::Request, response| {
                    assert_eq!(request.headers()["api-subscription-key"], "secret-key");
                    let url = reqwest::Url::parse(&format!("http://test{}", request.uri())).unwrap();
                    let params: BTreeMap<_, _> = url.query_pairs().into_owned().collect();
                    assert_eq!(params["language_code"], expected_language);
                    assert_eq!(params["mode"], mode);
                    for (key, value) in [
                        ("model", "saaras:v4"),
                        ("stream_type", "balanced"),
                        ("endpointing", "vad"),
                        ("encoding", "linear16"),
                        ("sample_rate", "16000"),
                        ("silence_duration_ms", "500"),
                    ] {
                        assert_eq!(params[key], value);
                    }
                    assert_eq!(params["prompt"], "The listener is watching or listening to: एक नाम & spelling. Prefer these spellings.");
                    Ok(response)
                })
                .await
                .unwrap();
                say(&mut ws, json!({"event": "session.begin"})).await;
                ws
            });
            let _session = sarvam.connect().await.unwrap();
            let _ws = server.await.unwrap();
        }
    }

    #[tokio::test]
    async fn partials_and_finals_pair_per_utterance_in_english_mode() {
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", Some("en"), String::new());
        let (mut session, mut server) = connect(sarvam, &mut sockets).await;
        for text in ["नमस्ते", "नमस्ते दोस्तों"] {
            say(&mut server, json!({"event": "transcript.partial", "utterance_idx": 0, "text": text})).await;
            assert_eq!(event(&mut session.events).await, ProviderEvent::Partial { source: text.into(), translation: String::new() });
        }
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "Hello friends."})).await;
        assert_final(event(&mut session.events).await, "नमस्ते दोस्तों", "Hello friends.");
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 1, "text": "Thank you."})).await;
        assert_final(event(&mut session.events).await, "", "Thank you.");
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 1, "text": "Thank you."})).await;
        say(&mut server, json!({"event": "session.end"})).await;
        assert_eq!(event(&mut session.events).await, ProviderEvent::Closed(None));
    }

    #[tokio::test]
    async fn a_final_after_a_later_final_is_reported_not_dropped_silently() {
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", Some("en"), String::new());
        let (mut session, mut server) = connect(sarvam, &mut sockets).await;
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 1, "text": "Second."})).await;
        assert_final(event(&mut session.events).await, "", "Second.");
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "First."})).await;
        assert!(matches!(event(&mut session.events).await, ProviderEvent::Warning(_)));
    }

    #[tokio::test]
    async fn cascade_runs_concurrently_without_blocking_later_partials_and_keeps_fifo() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", Some("ta"), http);
        let (mut session, mut server) = connect(sarvam, &mut sockets).await;
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "पहला"})).await;
        assert_pending(event(&mut session.events).await, "पहला");
        let first = call(&mut calls).await;
        assert_eq!(first.auth, "secret-key");
        assert_eq!(first.body["model"], "mayura:v1");
        assert_eq!(first.body["mode"], "modern-colloquial");
        assert_eq!(first.body["output_script"], "fully-native");
        // While the first translation is still pending, new partials and finals flow immediately.
        say(&mut server, json!({"event": "transcript.partial", "utterance_idx": 1, "text": "दूसरा"})).await;
        assert_eq!(event(&mut session.events).await, ProviderEvent::Partial { source: "दूसरा".into(), translation: String::new() });
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 1, "text": "दूसरा"})).await;
        assert_pending(event(&mut session.events).await, "दूसरा");
        let second = call(&mut calls).await;
        second.reply.send((200, json!({"translated_text": "இரண்டாவது"}))).unwrap();
        session.audio.send((Instant::now(), vec![0.5; 800])).await.unwrap();
        assert_eq!(next_json(&mut server).await["event"], "audio_input", "HTTP does not block audio");
        assert!(session.events.try_recv().is_err(), "later translation must wait in FIFO order");
        first.reply.send((200, json!({"translated_text": "முதலாவது"}))).unwrap();
        assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: "முதலாவது".into() });
        assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: "இரண்டாவது".into() });
    }

    #[tokio::test]
    async fn mayura_falls_back_on_422_and_auto_source_uses_detected_odia() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (mut session, mut server) = connect(provider(endpoint, "auto", Some("ta"), http), &mut sockets).await;
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "ନମସ୍କାର", "language": "or-IN"})).await;
        assert_pending(event(&mut session.events).await, "ନମସ୍କାର");
        let first = call(&mut calls).await;
        assert_eq!(first.body["source_language_code"], "od-IN");
        assert_eq!(first.body["target_language_code"], "ta-IN");
        assert_eq!(first.body["model"], "mayura:v1");
        first.reply.send((422, json!({"error": {"message": "unsupported pair"}}))).unwrap();
        let fallback = call(&mut calls).await;
        assert_eq!(fallback.body["model"], "sarvam-translate:v1");
        assert_eq!(fallback.body["mode"], "formal");
        assert!(fallback.body.get("output_script").is_none());
        assert_eq!(fallback.body["source_language_code"], "od-IN");
        fallback.reply.send((200, json!({"translated_text": "வணக்கம்"}))).unwrap();
        assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: "வணக்கம்".into() });
    }

    #[tokio::test]
    async fn a_line_longer_than_the_model_limit_is_translated_whole() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (mut session, mut server) = connect(provider(endpoint, "hi", Some("ta"), http), &mut sockets).await;
        let line = format!("{} {}", "क".repeat(900), "ख".repeat(300));
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": line})).await;
        assert_pending(event(&mut session.events).await, &line);
        for (input, reply) in [("क".repeat(900), "one"), ("ख".repeat(300), "two")] {
            let part = call(&mut calls).await;
            assert_eq!(part.body["input"], input);
            part.reply.send((200, json!({"translated_text": reply}))).unwrap();
        }
        assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: "one two".into() });
    }

    #[tokio::test]
    async fn a_permanent_error_in_a_running_session_rejects_the_next_connect() {
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", None, String::new());
        let (mut session, mut server) = connect(sarvam.clone(), &mut sockets).await;
        say(&mut server, json!({"event": "error", "is_fatal": true, "status_code": 400, "message": "bad setting for secret-key"})).await;
        assert!(matches!(event(&mut session.events).await, ProviderEvent::Closed(Some(_))));
        assert!(matches!(sarvam.connect().await, Err(ProviderError::Rejected(reason)) if reason == "bad setting for ***"));
    }

    #[tokio::test]
    async fn translation_via_the_relay_sends_the_token_as_a_bearer_header() {
        let (url, request) = crate::context::tests::serve_once("200 OK", "", json!({"translated_text": "வணக்கம்"}).to_string());
        let mut config = EngineConfig::new("hi", Some("ta".into()), Secret::new("doot-token-123"));
        config.relay = Some(url.split("/v1beta").next().unwrap().to_owned());
        let translator = SarvamRealtime::new(&config).translator();
        assert_eq!(translator.request("नमस्ते", "hi", "ta", "mayura:v1").await.unwrap().as_deref(), Some("வணக்கம்"));
        let (head, _) = request.recv().unwrap();
        assert!(head.starts_with("POST /v1/text/sarvam/translate HTTP/1.1"), "{head}");
        assert!(head.to_lowercase().contains("authorization: bearer doot-token-123"), "{head}");
        assert!(!head.to_lowercase().contains("api-subscription-key") && !head.lines().next().unwrap().contains("doot-token"), "{head}");
    }

    #[tokio::test]
    async fn translation_failures_warn_once_and_keep_the_source() {
        for status in [429, 500] {
            let (http, mut calls) = http_service().await;
            let (endpoint, mut sockets) = fake_service().await;
            let (mut session, mut server) = connect(provider(endpoint, "as", Some("ta"), http), &mut sockets).await;
            say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "নমস্কাৰ"})).await;
            assert_pending(event(&mut session.events).await, "নমস্কাৰ");
            let call = call(&mut calls).await;
            assert_eq!(call.body["model"], "sarvam-translate:v1");
            call.reply.send((status, json!({"error": {"message": "secret-key"}}))).unwrap();
            assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: String::new() });
            assert!(matches!(event(&mut session.events).await, ProviderEvent::Warning(reason) if reason.contains(&status.to_string()) && !reason.contains("secret-key")));
            say(&mut server, json!({"event": "session.end"})).await;
            assert_eq!(event(&mut session.events).await, ProviderEvent::Closed(None), "only one warning");
        }
    }

    #[tokio::test]
    async fn unsupported_and_undetected_languages_do_not_start_translation_calls() {
        assert!(speech_supports("or") && speech_supports("od") && speech_supports("auto"));
        assert!(translation_supports("auto", "ta") && !translation_supports("hi", "auto"));
        for (src, dst) in [("es", None), ("hi", Some("fr")), ("hi", Some("auto"))] {
            let result = provider("ws://127.0.0.1:1".into(), src, dst, String::new()).connect().await;
            assert!(matches!(result, Err(ProviderError::Rejected(_))));
        }
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (mut session, mut server) = connect(provider(endpoint, "auto", Some("ta"), http), &mut sockets).await;
        say(&mut server, json!({"event": "transcript.final", "text": "नमस्ते"})).await;
        assert_final(event(&mut session.events).await, "नमस्ते", "");
        assert!(matches!(event(&mut session.events).await, ProviderEvent::Warning(_)));
        assert!(calls.try_recv().is_err());
    }

    #[tokio::test]
    async fn rejected_setup_redacts_the_key_and_network_closes_stay_transient() {
        for code in [4000, 1003, 1011] {
            let (endpoint, mut sockets) = fake_service().await;
            let sarvam = provider(endpoint, "hi", None, String::new());
            let connecting = tokio::spawn(async move { sarvam.connect().await });
            let mut server = sockets.recv().await.unwrap();
            server.close(Some(CloseFrame { code: CloseCode::from(code), reason: "bad key secret-key".into() })).await.unwrap();
            let error = connecting.await.unwrap().err().unwrap();
            assert!(!error.to_string().contains("secret-key"));
            assert!(if code == 1011 { matches!(error, ProviderError::Connect(_)) } else { matches!(error, ProviderError::Rejected(_)) });
        }
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", None, String::new());
        let connecting = tokio::spawn(async move { sarvam.connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"event": "error", "is_fatal": true, "status_code": 401, "message": "bad secret-key"})).await;
        assert!(matches!(connecting.await.unwrap(), Err(ProviderError::Rejected(reason)) if reason == "bad ***"));
    }

    #[tokio::test]
    async fn an_end_marker_finishes_the_turn_and_audio_resumes() {
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", None, String::new());
        let (mut session, mut server) = connect(sarvam.clone(), &mut sockets).await;
        session.audio.send((Instant::now(), vec![0.5, -0.5, 2.0])).await.unwrap();
        let pcm = next_json(&mut server).await;
        assert_eq!(BASE64.decode(pcm["audio"].as_str().unwrap().as_bytes()).unwrap(), [0xff, 0x3f, 0x01, 0xc0, 0xff, 0x7f]);
        say(&mut server, json!({"event": "transcript.partial", "utterance_idx": 0, "text": "नमस्ते"})).await;
        assert!(matches!(event(&mut session.events).await, ProviderEvent::Partial { .. }));
        session.audio.send((Instant::now(), Vec::new())).await.unwrap();
        let silence = next_json(&mut server).await;
        assert_eq!(BASE64.decode(silence["audio"].as_str().unwrap().as_bytes()).unwrap(), vec![0; SILENCE_SAMPLES * 2]);
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "नमस्ते दोस्तों।"})).await;
        assert_final(event(&mut session.events).await, "नमस्ते दोस्तों।", "");
        session.audio.send((Instant::now(), vec![0.1; 800])).await.unwrap();
        assert_eq!(next_json(&mut server).await["event"], "audio_input");
        drop(session.audio);
        assert_eq!(next_json(&mut server).await, json!({"event": "end"}));
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 1, "text": "धन्यवाद।"})).await;
        say(&mut server, json!({"event": "session.end"})).await;
        assert_final(event(&mut session.events).await, "धन्यवाद।", "");
        assert_eq!(session.events.recv().await, None);
        assert_eq!(sarvam.sent_samples().load(Ordering::Relaxed), (3 + SILENCE_SAMPLES + 800) as u64);
    }

    #[test]
    fn the_first_prompt_has_the_glossary_without_a_hint_or_learning() {
        let config = EngineConfig { glossary: vec!["Virat Kohli".into()], ..EngineConfig::new("hi", None, Secret::new("k")) };
        let sarvam = SarvamRealtime::new(&config);
        let url = sarvam.url(&sarvam.prompt.borrow()).unwrap();
        assert_eq!(url.query_pairs().find(|(key, _)| key == "prompt").unwrap().1, "Known names and terms: Virat Kohli. Prefer these spellings.");
    }

    #[tokio::test]
    async fn prompt_updates_reach_the_live_session_and_reconnections() {
        let (endpoint, mut sockets) = fake_service().await;
        let sarvam = provider(endpoint, "hi", None, String::new());
        let (_session, mut server) = connect(sarvam.clone(), &mut sockets).await;
        let control = sarvam.as_ref().clone();
        control.set_prompt("New names & spellings".into());
        assert_eq!(next_json(&mut server).await, json!({"event": "config.update", "prompt": "New names & spellings"}));
        assert_eq!(sarvam.url(&sarvam.prompt.borrow()).unwrap().query_pairs().find(|(key, _)| key == "prompt").unwrap().1, "New names & spellings");
        sarvam.set_prompt(String::new());
        assert_eq!(next_json(&mut server).await, json!({"event": "config.update", "prompt": ""}));
    }

    #[tokio::test]
    async fn keepalive_runs_while_no_audio_arrives() {
        let (endpoint, mut sockets) = fake_service().await;
        let (_session, mut server) = connect(provider(endpoint, "hi", None, String::new()), &mut sockets).await;
        tokio::time::pause();
        tokio::time::advance(PING_INTERVAL).await;
        assert_eq!(next_json(&mut server).await, json!({"event": "ping"}));
    }

    #[test]
    fn input_limits_count_unicode_characters_and_keep_every_word() {
        assert_eq!(chunks("नमस्ते दुनिया फिर", 12), ["नमस्ते", "दुनिया फिर"]);
        assert_eq!(chunks("unbrokenword", 5), ["unbro", "kenwo", "rd"]);
        assert_eq!(chunks("small text", 10), ["small text"]);
        assert_eq!(speech_code("od"), "or-IN");
        assert_eq!(text_code("or-IN"), "od-IN");
        assert_eq!(SarvamRealtime::new(&EngineConfig::new("hi", None, Secret::new("k"))).model, "saaras:v4");
    }

    #[tokio::test]
    async fn translation_deadline_keeps_source_and_warns_once() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (mut session, mut server) = connect(provider(endpoint, "hi", Some("ta"), http), &mut sockets).await;
        say(&mut server, json!({"event": "transcript.final", "text": "नमस्ते"})).await;
        assert_pending(event(&mut session.events).await, "नमस्ते");
        let _held = call(&mut calls).await;
        tokio::time::pause();
        tokio::time::advance(TRANSLATE_TIMEOUT).await;
        assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: String::new() });
        assert!(matches!(event(&mut session.events).await, ProviderEvent::Warning(reason) if reason.contains("timed out")));
        say(&mut server, json!({"event": "session.end"})).await;
        assert_eq!(event(&mut session.events).await, ProviderEvent::Closed(None));
    }

    #[tokio::test]
    async fn stop_has_one_bounded_deadline_for_server_and_translation() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (session, mut server) = connect(provider(endpoint, "hi", Some("ta"), http), &mut sockets).await;
        let ProviderConnection { audio, mut events } = session;
        say(&mut server, json!({"event": "transcript.final", "text": "नमस्ते"})).await;
        assert_pending(event(&mut events).await, "नमस्ते");
        let _held = call(&mut calls).await;
        drop(audio);
        assert_eq!(next_json(&mut server).await, json!({"event": "end"}));
        tokio::time::pause();
        tokio::time::advance(FLUSH_CAP).await;
        assert_eq!(event(&mut events).await, ProviderEvent::TranslationReady { translation: String::new() });
        assert!(matches!(event(&mut events).await, ProviderEvent::Warning(_)));
        assert_eq!(events.recv().await, None);
    }

    #[tokio::test]
    async fn stop_waits_for_a_pending_translation_after_session_end() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (session, mut server) = connect(provider(endpoint, "hi", Some("ta"), http), &mut sockets).await;
        let ProviderConnection { audio, mut events } = session;
        drop(audio);
        assert_eq!(next_json(&mut server).await, json!({"event": "end"}));
        say(&mut server, json!({"event": "transcript.final", "text": "नमस्ते"})).await;
        assert_pending(event(&mut events).await, "नमस्ते");
        say(&mut server, json!({"event": "session.end"})).await;
        let call = call(&mut calls).await;
        call.reply.send((200, json!({"translated_text": "வணக்கம்"}))).unwrap();
        assert_eq!(event(&mut events).await, ProviderEvent::TranslationReady { translation: "வணக்கம்".into() });
        assert_eq!(events.recv().await, None);
    }

    #[tokio::test]
    async fn cascade_flushes_pending_translations_before_closed() {
        let (http, mut calls) = http_service().await;
        let (endpoint, mut sockets) = fake_service().await;
        let (mut session, mut server) = connect(provider(endpoint, "hi", Some("ta"), http), &mut sockets).await;
        say(&mut server, json!({"event": "transcript.final", "utterance_idx": 0, "text": "नमस्ते"})).await;
        assert_pending(event(&mut session.events).await, "नमस्ते");
        let held = call(&mut calls).await;
        say(&mut server, json!({"event": "session.end"})).await;
        tokio::task::yield_now().await;
        assert!(session.events.try_recv().is_err(), "Closed must wait for pending translation");
        held.reply.send((200, json!({"translated_text": "வணக்கம்"}))).unwrap();
        assert_eq!(event(&mut session.events).await, ProviderEvent::TranslationReady { translation: "வணக்கம்".into() });
        assert_eq!(event(&mut session.events).await, ProviderEvent::Closed(None));
    }
}
