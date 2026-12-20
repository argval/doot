//! OpenAI Realtime over WebSocket: a speech route in the app and the CLI.
//! With a target language it runs `gpt-realtime-translate`: one continuous stream
//! with no turns, so the core ends caption lines itself. Without one it runs
//! `gpt-live-transcribe` with the core's speech marks and one commit per activity.
//! Built from the docs of 2026-11-13; checked against a local fake server and live.

use crate::audio::SAMPLE_RATE;
use crate::config::{EngineConfig, Secret};
use crate::gemini::{Activity, ActivityEnd, AudioSpan, Mark, SOFT_SPLIT_MIN, Sink, Stream, Ws, json_of};
use crate::lag::{self, SentenceCount, TranslationLag};
use crate::provider::{ProviderConnection, ProviderError, ProviderEvent, SendDelays, SpeechProvider, Timed};
use crate::relay;
use crate::text::{append_committed, join_continuation, join_continuation_with_offset, normalize, snapshot_after_committed, split_finished_prefix, split_sentence};
use data_encoding::BASE64;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::mem::take;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::{Instant, sleep_until, timeout};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::header::AUTHORIZATION;
use tokio_tungstenite::tungstenite::{self, Message};

const ENDPOINT: &str = "wss://api.openai.com/v1/realtime";
const TRANSLATE_MODEL: &str = "gpt-realtime-translate";
const TRANSCRIBE_MODEL: &str = "gpt-live-transcribe";
/// Source transcript inside a translation session (the model in the docs' example).
const SOURCE_MODEL: &str = "gpt-realtime-whisper";
/// Both models take 24 kHz mono PCM16 only.
const RATE: u32 = 24_000;
/// Translation has no turns: no new text for this long ends the open caption.
const CAPTION_IDLE: Duration = Duration::from_millis(1_200);
/// A line with no translation yet waits longer: live, translation trailed the source by up to 4 s.
const UNTRANSLATED_IDLE: Duration = Duration::from_secs(5);
/// Caption text trails its audio by about this much (Gemini's estimate, not measured here).
const CAPTION_LAG: Duration = Duration::from_millis(1_500);
/// doot-legacy found live that a commit needs 100 ms of audio. The docs give no minimum.
const MIN_COMMIT: usize = RATE as usize / 10;
const SETUP_TIMEOUT: Duration = Duration::from_secs(8);
const SEND_TIMEOUT: Duration = Duration::from_secs(10);
/// Longest wait after Stop for the last words.
const FLUSH_CAP: Duration = Duration::from_secs(3);
/// Bound both unacknowledged commits and items waiting for a missing transcript.
const MAX_QUEUED_COMMITS: usize = 8;

pub struct OpenAiRealtime {
    /// The OpenAI key, or the Doot session token in relay mode. Both go in a bearer header.
    api_key: Secret,
    endpoint: String,
    /// Relay mode: relay refusals are read.
    relay: bool,
    source: String,
    /// `None` = transcription only.
    target: Option<String>,
    model: String,
    sent: Arc<AtomicU64>,
    delays: SendDelays,
}

impl OpenAiRealtime {
    pub fn new(config: &EngineConfig) -> Self {
        let default = if config.dst_lang.is_some() { TRANSLATE_MODEL } else { TRANSCRIBE_MODEL };
        Self {
            api_key: config.api_key.clone(),
            endpoint: config.relay.as_deref().map_or_else(|| ENDPOINT.into(), |base| relay::url(base, "/v1/live/openai")),
            relay: config.relay.is_some(),
            source: config.src_lang.clone(),
            target: config.dst_lang.clone(),
            model: config.model.clone().unwrap_or_else(|| default.into()),
            sent: Arc::default(),
            delays: SendDelays::default(),
        }
    }

    /// Translation names the model in the URL; transcription sets it in the session.
    fn url(&self) -> String {
        match self.target {
            Some(_) => format!("{}/translations?model={}", self.endpoint, self.model),
            None => format!("{}?intent=transcription", self.endpoint),
        }
    }

    fn session_update(&self) -> Value {
        if let Some(target) = &self.target {
            return json!({"type": "session.update", "session": {"audio": {
                "input": {"transcription": {"model": SOURCE_MODEL}},
                "output": {"language": target},
            }}});
        }
        let mut transcription = json!({"model": self.model, "delay": "low"});
        if self.source != "auto" {
            transcription["languages"] = json!([self.source]);
        }
        json!({"type": "session.update", "session": {"type": "transcription", "audio": {"input": {
            "format": {"type": "audio/pcm", "rate": RATE},
            "transcription": transcription,
            "turn_detection": null,
        }}}})
    }

    fn redact(&self, text: impl ToString) -> String {
        let key = self.api_key.expose();
        if key.is_empty() { text.to_string() } else { text.to_string().replace(key, "***") }
    }

    /// Opens the socket and configures the session: `session.created`, then
    /// `session.update`, then `session.updated`.
    async fn open(&self) -> Result<ProviderConnection, ProviderError> {
        let mut request = self.url().into_client_request().map_err(|e| ProviderError::Rejected(e.to_string()))?;
        request.headers_mut().insert(AUTHORIZATION, relay::bearer(&self.api_key)?);
        let (mut ws, _) = tokio_tungstenite::connect_async(request).await.map_err(|e| self.handshake_error(e))?;
        let transient = |e: tungstenite::Error| ProviderError::Connect(self.redact(e));
        let setup = async {
            loop {
                match ws.next().await {
                    Some(Ok(Message::Close(frame))) => {
                        if let Some(refusal) = relay::closed(self.relay, frame.as_ref()) {
                            return Err(refusal);
                        }
                        return Err(ProviderError::Connect(self.redact(frame.map_or("closed during setup".into(), |f| format!("{} {}", u16::from(f.code), f.reason)))));
                    }
                    Some(Ok(message)) => {
                        let Some(message) = json_of(&message) else { continue };
                        match message["type"].as_str() {
                            Some("session.created") => ws.send(Message::Text(self.session_update().to_string().into())).await.map_err(transient)?,
                            Some("session.updated") => return Ok(()),
                            Some("error") => return Err(ProviderError::Rejected(self.redact(error_text(&message)))),
                            _ => {}
                        }
                    }
                    Some(Err(e)) => return Err(transient(e)),
                    None => return Err(ProviderError::Connect("closed during setup".into())),
                }
            }
        };
        timeout(SETUP_TIMEOUT, setup).await.map_err(|_| ProviderError::Connect("setup timed out".into()))??;
        let (audio, audio_rx) = mpsc::channel(64);
        let (event_tx, events) = mpsc::channel(32);
        let captions = if self.target.is_some() { Captions::Lines(Lines::default()) } else { Captions::Items(Items::default()) };
        let session = Session { captions, activity: Activity::default(), buffered: 0, upsample: Upsample::default(), last_audio: None, sent: self.sent.clone(), delays: self.delays.clone(), relay: self.relay };
        tokio::spawn(run_session(ws, audio_rx, event_tx, session));
        Ok(ProviderConnection { audio, events })
    }

    /// In relay mode the relay's refusal code decides; otherwise the OpenAI status does.
    fn handshake_error(&self, e: tungstenite::Error) -> ProviderError {
        if self.relay && let Some(refusal) = relay::refused(&e) {
            return refusal;
        }
        let tungstenite::Error::Http(response) = &e else { return ProviderError::Connect(self.redact(e)) };
        let code = response.status().as_u16();
        let hint = match code {
            400 | 404 => "check the OpenAI model and settings",
            401 | 403 => "check the OpenAI API key and its model access",
            _ => return ProviderError::Connect(format!("HTTP {code}")),
        };
        ProviderError::Rejected(format!("HTTP {code}: {hint}"))
    }
}

impl SpeechProvider for OpenAiRealtime {
    async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
        self.open().await
    }

    fn send_delays(&self) -> SendDelays {
        self.delays.clone()
    }

    fn sent_samples(&self) -> Arc<AtomicU64> {
        self.sent.clone()
    }
}

fn error_text(message: &Value) -> String {
    message["error"]["message"].as_str().unwrap_or("OpenAI returned an error").to_owned()
}

/// State of one connection.
struct Session {
    captions: Captions,
    /// Transcription only: the core's speech marks.
    activity: Activity,
    /// 24 kHz samples appended since the last commit.
    buffered: usize,
    upsample: Upsample,
    last_audio: Option<Instant>,
    sent: Arc<AtomicU64>,
    delays: SendDelays,
    /// Relay close codes end the session with `Failed`.
    relay: bool,
}

impl Session {
    fn translating(&self) -> bool {
        matches!(self.captions, Captions::Lines(_))
    }

    /// End of the audio sent so far, moved back by the caption lag.
    fn lagged_now(&self) -> Instant {
        let last = self.last_audio.unwrap_or_else(Instant::now);
        last.checked_sub(CAPTION_LAG).unwrap_or(last)
    }

    fn on_message(&mut self, message: &Value) -> Vec<ProviderEvent> {
        tracing::trace!(%message, "server message");
        let now = self.lagged_now();
        let text = |key: &str| message[key].as_str().unwrap_or_default();
        let item = text("item_id").to_owned();
        match (&mut self.captions, message["type"].as_str().unwrap_or_default()) {
            (Captions::Lines(lines), "session.input_transcript.delta") => lines.on_source(text("delta"), now),
            (Captions::Lines(lines), "session.output_transcript.delta") => lines.on_output(text("delta"), now),
            (Captions::Items(items), "input_audio_buffer.committed") => {
                if !item.is_empty() {
                    items.on_committed(item);
                }
                Vec::new()
            }
            (Captions::Items(items), "conversation.item.input_audio_transcription.delta") => items.on_delta(item, text("delta"), now),
            (Captions::Items(items), "conversation.item.input_audio_transcription.completed") => items.on_completed(item, text("transcript"), now),
            (Captions::Items(items), "conversation.item.input_audio_transcription.failed") => items.on_completed(item, "", now),
            (_, "error") => vec![ProviderEvent::Warning(format!("OpenAI: {}", error_text(message)))],
            _ => Vec::new(),
        }
    }

    fn finish(&mut self) -> Vec<ProviderEvent> {
        let now = self.lagged_now();
        match &mut self.captions {
            Captions::Lines(lines) => lines.finish(now),
            Captions::Items(items) => items.finish(now),
        }
    }

    fn is_open(&self) -> bool {
        match &self.captions {
            Captions::Lines(lines) => !lines.source.trim().is_empty() || !lines.translated.trim().is_empty(),
            Captions::Items(items) => !items.pending.is_empty() || !items.queued_commits.is_empty(),
        }
    }
}

/// Sends audio and reads captions until the host stops or the socket fails.
/// A failed socket ends with `Closed`, or `Failed` for a relay close code.
async fn run_session(ws: Ws, mut audio: mpsc::Receiver<Timed>, events: mpsc::Sender<ProviderEvent>, mut session: Session) {
    let lost = |reason: String| Some(ProviderEvent::Closed(Some(reason)));
    let (mut sink, mut stream) = ws.split();
    // A note about this session goes out after its open line is finished.
    let mut warning = None;
    let end = loop {
        let idle = match &session.captions {
            Captions::Lines(lines) => lines.idle_at,
            Captions::Items(_) => None,
        };
        let out = tokio::select! {
            frame = audio.recv() => match frame {
                None => {
                    let out = flush(&mut sink, &mut stream, &mut session).await;
                    send_all(&events, out).await;
                    break None;
                }
                // Pause or silence gate. Translation keeps its stream; transcription commits.
                Some((_, samples)) if samples.is_empty() => {
                    let mut out = Vec::new();
                    if let Some(span) = session.activity.close() {
                        match commit(&mut sink, &mut session, ActivityEnd::Pause, span).await {
                            Ok(events) => out.extend(events),
                            Err(e) => break lost(e),
                        }
                    } else {
                        let now = session.lagged_now();
                        if let Captions::Items(items) = &mut session.captions {
                            out.extend(items.on_pause_reached(now));
                        }
                    }
                    out
                }
                Some(frame) => match send_frame(&mut sink, &mut session, frame).await {
                    Ok(out) => out,
                    Err(e) => break lost(e),
                },
            },
            message = stream.next() => match message {
                Some(Ok(Message::Close(frame))) => match relay::closed(session.relay, frame.as_ref()) {
                    Some(problem) => break Some(ProviderEvent::Failed(problem)),
                    None => break lost(frame.map_or("closed".into(), |f| format!("{} {}", u16::from(f.code), f.reason))),
                },
                Some(Ok(message)) => json_of(&message).map(|m| session.on_message(&m)).unwrap_or_default(),
                Some(Err(e)) => break lost(e.to_string()),
                None => break lost("closed".into()),
            },
            _ = sleep_until(idle.unwrap_or_else(Instant::now)), if idle.is_some() => session.finish(),
        };
        if !send_all(&events, out).await {
            return;
        }
        if matches!(&session.captions, Captions::Items(items) if items.pending.len() > MAX_QUEUED_COMMITS) {
            // Flush received words in order. A new connection isolates late replies for the missing item.
            warning = Some(ProviderEvent::Warning("OpenAI missed a transcript. Reconnecting to resume captions.".into()));
            break Some(ProviderEvent::Reconnect);
        }
        if let Captions::Lines(lines) = &mut session.captions && let Some(behind) = lines.behind.take() {
            warning = Some(lag::skipped("OpenAI", behind));
            break Some(ProviderEvent::Reconnect);
        }
    };
    if let Some(end) = end {
        let out = session.finish().into_iter().chain(warning).collect();
        if send_all(&events, out).await {
            let _ = events.send(end).await;
        }
    }
}

async fn send_all(events: &mpsc::Sender<ProviderEvent>, out: Vec<ProviderEvent>) -> bool {
    for event in out {
        if events.send(event).await.is_err() {
            return false;
        }
    }
    true
}

async fn send_text(sink: &mut Sink, text: String) -> Result<(), String> {
    match timeout(SEND_TIMEOUT, sink.send(Message::Text(text.into()))).await {
        Ok(Ok(())) => Ok(()),
        Ok(Err(e)) => Err(e.to_string()),
        Err(_) => Err("send timed out".into()),
    }
}

/// Translation streams every frame. Transcription sends only audio inside an activity
/// and commits at its end; audio outside one is never transcribed, so it is not sent.
async fn send_frame(sink: &mut Sink, session: &mut Session, frame: Timed) -> Result<Vec<ProviderEvent>, String> {
    let marks = if session.translating() { vec![Mark::Audio(frame)] } else { session.activity.plan(frame) };
    let mut out = Vec::new();
    for mark in marks {
        match mark {
            Mark::Start { at } => {
                if let Captions::Items(items) = &mut session.captions {
                    items.on_activity_start(at);
                }
            }
            Mark::End { reason, span } => {
                out.extend(commit(sink, session, reason, span).await?);
            }
            Mark::Audio((at, samples)) => {
                if matches!(&session.captions, Captions::Items(items) if items.active_start.is_none()) {
                    continue;
                }
                let pcm = session.upsample.push(&samples);
                let kind = if session.translating() { "session.input_audio_buffer.append" } else { "input_audio_buffer.append" };
                send_text(sink, json!({"type": kind, "audio": BASE64.encode(&pcm16(&pcm))}).to_string()).await?;
                session.delays.record(at);
                if !session.translating() {
                    session.buffered += pcm.len();
                }
                session.sent.fetch_add(samples.len() as u64, Ordering::Relaxed);
                let end = at + Duration::from_secs_f64(samples.len() as f64 / f64::from(SAMPLE_RATE));
                session.last_audio = Some(session.last_audio.map_or(end, |last| last.max(end)));
                let now = session.lagged_now();
                if let Captions::Items(items) = &mut session.captions {
                    out.extend(items.split_long(now));
                }
            }
            Mark::PauseReached => {
                let now = session.lagged_now();
                if let Captions::Items(items) = &mut session.captions {
                    out.extend(items.on_pause_reached(now));
                }
            }
        }
    }
    Ok(out)
}

/// Ends one transcription turn. A short turn is padded with silence to the minimum.
async fn commit(sink: &mut Sink, session: &mut Session, reason: ActivityEnd, span: AudioSpan) -> Result<Vec<ProviderEvent>, String> {
    if session.buffered == 0 {
        return Ok(Vec::new());
    }
    if session.buffered < MIN_COMMIT {
        let pad = vec![0.0; MIN_COMMIT - session.buffered];
        send_text(sink, json!({"type": "input_audio_buffer.append", "audio": BASE64.encode(&pcm16(&pad))}).to_string()).await?;
    }
    session.buffered = 0;
    send_text(sink, json!({"type": "input_audio_buffer.commit"}).to_string()).await?;
    let mut out = Vec::new();
    if let Captions::Items(items) = &mut session.captions {
        out.extend(items.on_commit(reason, span));
    }
    Ok(out)
}

/// On Stop: transcription commits the open turn and waits for its transcripts;
/// translation sends `session.close` and reads until `session.closed`.
/// Both end after `FLUSH_CAP`. Returns every event, the last captions included.
async fn flush(sink: &mut Sink, stream: &mut Stream, session: &mut Session) -> Vec<ProviderEvent> {
    let mut out = Vec::new();
    let _ = timeout(FLUSH_CAP, async {
        let sent = if session.translating() {
            send_text(sink, json!({"type": "session.close"}).to_string()).await.map(|()| Vec::new())
        } else if let Some(span) = session.activity.close() {
            commit(sink, session, ActivityEnd::Pause, span).await
        } else {
            let now = session.lagged_now();
            if let Captions::Items(items) = &mut session.captions {
                Ok(items.on_pause_reached(now))
            } else {
                Ok(Vec::new())
            }
        };
        let Ok(initial) = sent else { return };
        out.extend(initial);
        if !session.translating() && !session.is_open() {
            return;
        }
        while let Some(Ok(message)) = stream.next().await {
            let Some(message) = json_of(&message) else { continue };
            if message["type"] == "session.closed" {
                return;
            }
            out.extend(session.on_message(&message));
            if !session.translating() && !session.is_open() {
                return;
            }
        }
    })
    .await;
    out.extend(session.finish());
    let _ = timeout(Duration::from_secs(1), sink.close()).await;
    out
}

enum Captions {
    Lines(Lines),
    Items(Items),
}

/// Translation captions. The two streams arrive as raw text pieces with no turns:
/// a finished translated sentence ends a line, and so does a pause in the text
/// (`CAPTION_IDLE`, or `UNTRANSLATED_IDLE` while the translation has not started).
#[derive(Default)]
struct Lines {
    source: String,
    translated: String,
    emitted: (String, String),
    start: Option<Instant>,
    idle_at: Option<Instant>,
    /// Finished sentences in each stream since the last pause, for `lag`.
    heard: SentenceCount,
    spoken: SentenceCount,
    lag: TranslationLag,
    /// Set when the translation trails its audio by more than `lag::MAX_TRANSLATION_LAG`.
    behind: Option<Duration>,
}

impl Lines {
    fn on_source(&mut self, delta: &str, now: Instant) -> Vec<ProviderEvent> {
        self.source.push_str(delta);
        self.lag.source(self.heard.push(delta), now);
        self.show(now)
    }

    fn on_output(&mut self, delta: &str, now: Instant) -> Vec<ProviderEvent> {
        self.translated.push_str(delta);
        if let Some(behind) = self.lag.translated(self.spoken.push(delta), now) {
            self.behind = Some(behind);
        }
        self.show(now)
    }

    /// Sends the changed text, then splits off each finished translated sentence. The
    /// source runs ahead, so a line gets one source sentence, or all of it if none is finished.
    fn show(&mut self, now: Instant) -> Vec<ProviderEvent> {
        let idle = if self.translated.trim().is_empty() { UNTRANSLATED_IDLE } else { CAPTION_IDLE };
        self.idle_at = Some(Instant::now() + idle);
        self.start.get_or_insert(now);
        let mut out = Vec::new();
        while let Some((done, rest)) = split_sentence(&self.translated) {
            let start = self.start.unwrap_or(now);
            let (source, source_rest) = split_sentence(&self.source).unwrap_or_else(|| (normalize(&take(&mut self.source)), String::new()));
            out.push(ProviderEvent::Final { source, translation: done, start, end: now.max(start) });
            // Raw pieces continue mid-word, so the rest keeps a trailing space only if it had one.
            let space = |raw: &str| if raw.ends_with(' ') { " " } else { "" };
            self.source = format!("{source_rest}{}", if source_rest.is_empty() { "" } else { space(&self.source) });
            self.translated = format!("{rest}{}", space(&self.translated));
            self.start = Some(now.max(start));
            self.emitted = Default::default();
        }
        let text = (normalize(&self.source), normalize(&self.translated));
        if text != self.emitted && (!text.0.is_empty() || !text.1.is_empty()) {
            self.emitted = text.clone();
            out.push(ProviderEvent::Partial { source: text.0, translation: text.1 });
        }
        out
    }

    /// Ends the open line. It also follows a pause in the text, when the translation has caught up,
    /// so the sentence count starts again.
    fn finish(&mut self, now: Instant) -> Vec<ProviderEvent> {
        let (source, translation) = (normalize(&take(&mut self.source)), normalize(&take(&mut self.translated)));
        let start = self.start.take().unwrap_or(now);
        self.idle_at = None;
        (self.heard, self.spoken, self.lag) = Default::default();
        self.emitted = Default::default();
        if source.is_empty() && translation.is_empty() {
            return Vec::new();
        }
        vec![ProviderEvent::Final { source, translation, start, end: now.max(start) }]
    }
}

#[derive(Debug, Clone, Copy)]
struct CommittedTurn {
    reason: ActivityEnd,
    span: AudioSpan,
}

struct PendingItem {
    id: String,
    text: String,
    /// Prefix of this item's deltas already emitted via soft sentence splitting.
    committed: String,
    completed: bool,
    /// Real audio span and cut reason once the item's activity was committed.
    turn: Option<CommittedTurn>,
}

/// Transcription captions, one per committed turn (an `item_id`). Completions can
/// arrive out of order, so only the oldest open turn is shown; later ones wait.
/// Incomplete sentences at forced length cuts carry into the next item until a
/// sentence end or pause boundary arrives.
#[derive(Default)]
struct Items {
    pending: VecDeque<PendingItem>,
    /// Commits whose `item_id` has not appeared yet, oldest first (bounded).
    queued_commits: VecDeque<CommittedTurn>,
    /// Incomplete sentence tail carried from a forced length cut.
    carry: String,
    /// Real speech end of the activity that left `carry`, used if silence flushes `carry`.
    carry_end: Option<Instant>,
    /// Real speech start of the currently streaming (not-yet-committed) activity.
    active_start: Option<Instant>,
    emitted: String,
    start: Option<Instant>,
}

impl Items {
    fn on_activity_start(&mut self, at: Instant) {
        self.active_start = Some(at);
    }

    fn on_commit(&mut self, reason: ActivityEnd, span: AudioSpan) -> Vec<ProviderEvent> {
        self.active_start = None;
        let turn = CommittedTurn { reason, span };
        if let Some(item) = self.pending.iter_mut().find(|item| item.turn.is_none()) {
            item.turn = Some(turn);
            return Vec::new();
        }
        let mut out = Vec::new();
        while self.queued_commits.len() >= MAX_QUEUED_COMMITS {
            if let Some(evicted) = self.queued_commits.pop_front()
                && evicted.reason == ActivityEnd::Pause
                && !self.carry.is_empty()
                && self.pending.is_empty()
            {
                out.extend(self.flush_carry(evicted.span.end));
            }
        }
        self.queued_commits.push_back(turn);
        out
    }

    fn on_committed(&mut self, id: String) {
        let _ = self.item(id);
    }

    /// Quiet after a forced length cut reached `SILENCE_MS` (or Pause/Stop): prevent resumed
    /// speech from merging by upgrading an in-flight cut to `Pause` or flushing `carry`.
    fn on_pause_reached(&mut self, now: Instant) -> Vec<ProviderEvent> {
        if let Some(turn) = self.queued_commits.back_mut() {
            turn.reason = ActivityEnd::Pause;
            return Vec::new();
        }
        if let Some(item) = self.pending.back_mut()
            && let Some(turn) = &mut item.turn
        {
            turn.reason = ActivityEnd::Pause;
            return Vec::new();
        }
        if !self.carry.is_empty() && self.pending.is_empty() {
            return self.flush_carry(now);
        }
        Vec::new()
    }

    fn on_delta(&mut self, id: String, delta: &str, now: Instant) -> Vec<ProviderEvent> {
        self.item(id).text.push_str(delta);
        self.show(now)
    }

    fn on_completed(&mut self, id: String, transcript: &str, now: Instant) -> Vec<ProviderEvent> {
        let item = self.item(id);
        item.text = transcript.to_owned();
        item.completed = true;
        let mut out = Vec::new();
        while self.pending.front().is_some_and(|front| front.completed) {
            let front = self.pending.pop_front().unwrap();
            let relative = snapshot_after_committed(&front.text, &front.committed);
            let combined = join_continuation(&self.carry, &relative);
            self.carry.clear();
            let reason = front.turn.map_or(ActivityEnd::Pause, |t| t.reason);
            let end = front.turn.map_or(now, |t| t.span.end);
            let start = self.start.take().or_else(|| front.turn.map(|t| t.span.start)).unwrap_or(end);
            let end = end.max(start);
            match reason {
                ActivityEnd::Pause => {
                    self.carry_end = None;
                    self.emitted.clear();
                    if !combined.is_empty() {
                        out.push(ProviderEvent::Final { source: combined, translation: String::new(), start, end });
                    }
                }
                ActivityEnd::Length => {
                    let (finished, tail) = split_finished_prefix(&combined);
                    if !finished.is_empty() {
                        out.push(ProviderEvent::Final { source: finished, translation: String::new(), start, end });
                        if !tail.is_empty() {
                            self.carry = tail;
                            self.start = Some(end);
                            self.carry_end = Some(end);
                        } else {
                            self.carry_end = None;
                        }
                        self.emitted.clear();
                    } else if !tail.is_empty() {
                        self.carry = tail;
                        self.start = Some(start);
                        self.carry_end = Some(end);
                    } else {
                        self.carry_end = None;
                        self.emitted.clear();
                    }
                }
            }
        }
        out.extend(self.show(now));
        out
    }

    fn item(&mut self, id: String) -> &mut PendingItem {
        let index = self.pending.iter().position(|item| item.id == id).unwrap_or_else(|| {
            let turn = self.queued_commits.pop_front();
            self.pending.push_back(PendingItem { id, text: String::new(), committed: String::new(), completed: false, turn });
            self.pending.len() - 1
        });
        &mut self.pending[index]
    }

    fn show(&mut self, now: Instant) -> Vec<ProviderEvent> {
        let mut out = Vec::new();
        let relative = self
            .pending
            .front()
            .map(|item| snapshot_after_committed(&item.text, &item.committed))
            .unwrap_or_default();
        let display = join_continuation(&self.carry, &relative);
        if !display.is_empty() && display != self.emitted {
            let start_time = self
                .pending
                .front()
                .and_then(|item| item.turn.map(|t| t.span.start))
                .or(self.active_start)
                .unwrap_or(now);
            self.start.get_or_insert(start_time);
            self.emitted = display.clone();
            out.push(ProviderEvent::Partial { source: display, translation: String::new() });
        }
        out.extend(self.split_long(now));
        out
    }

    /// Splits a finished sentence off a long open item during continuous speech.
    fn split_long(&mut self, now: Instant) -> Vec<ProviderEvent> {
        let Some(start) = self.start else { return Vec::new() };
        let end = now.max(start);
        if end - start < SOFT_SPLIT_MIN {
            return Vec::new();
        }
        let relative = self
            .pending
            .front()
            .map(|item| snapshot_after_committed(&item.text, &item.committed))
            .unwrap_or_default();
        let (display, next_offset) = join_continuation_with_offset(&self.carry, &relative);
        let Some((done, rest)) = split_sentence(&display) else { return Vec::new() };
        if done.len() > next_offset
            && let Some(front) = self.pending.front_mut()
        {
            let item_done = done[next_offset..].trim();
            if !item_done.is_empty() {
                front.committed = append_committed(&front.committed, item_done);
            }
        }
        self.carry.clear();
        self.carry_end = None;
        self.start = Some(end);
        self.emitted = rest.clone();
        vec![
            ProviderEvent::Final { source: done, translation: String::new(), start, end },
            ProviderEvent::Partial { source: rest, translation: String::new() },
        ]
    }

    fn flush_carry(&mut self, fallback_end: Instant) -> Vec<ProviderEvent> {
        let end = self.carry_end.take().unwrap_or(fallback_end);
        let start = self.start.take().unwrap_or(end);
        let source = take(&mut self.carry);
        self.emitted.clear();
        if source.is_empty() {
            return Vec::new();
        }
        vec![ProviderEvent::Final { source, translation: String::new(), start, end: end.max(start) }]
    }

    /// Stop or a lost socket: each open turn keeps the text that arrived, plus any carried tail.
    fn finish(&mut self, now: Instant) -> Vec<ProviderEvent> {
        let mut out = Vec::new();
        for item in take(&mut self.pending) {
            let relative = snapshot_after_committed(&item.text, &item.committed);
            let combined = join_continuation(&self.carry, &relative);
            self.carry.clear();
            self.carry_end = None;
            let end = item.turn.map_or(now, |t| t.span.end);
            let start = self.start.take().or_else(|| item.turn.map(|t| t.span.start)).unwrap_or(end);
            self.emitted.clear();
            if !combined.is_empty() {
                out.push(ProviderEvent::Final { source: combined, translation: String::new(), start, end: end.max(start) });
            }
        }
        if !self.carry.is_empty() {
            out.extend(self.flush_carry(now));
        }
        self.queued_commits.clear();
        self.active_start = None;
        out
    }
}

/// 16 kHz → 24 kHz by linear interpolation, continuous across chunks.
// ponytail: linear, as in doot-legacy; a windowed resampler (rubato) if accuracy suffers.
#[derive(Default)]
struct Upsample {
    /// Input samples from index `base` on, kept for the next output's neighbours.
    input: Vec<f32>,
    base: u64,
    next: u64,
}

impl Upsample {
    fn push(&mut self, samples: &[f32]) -> Vec<f32> {
        self.input.extend_from_slice(samples);
        let mut out = Vec::new();
        loop {
            // Output n sits at input position 2n/3.
            let position = self.next * 2;
            let (index, fraction) = ((position / 3 - self.base) as usize, (position % 3) as f32 / 3.0);
            let Some(&right) = self.input.get(index + 1) else { break };
            out.push(self.input[index] * (1.0 - fraction) + right * fraction);
            self.next += 1;
        }
        let used = (self.next * 2 / 3 - self.base) as usize;
        self.input.drain(..used.min(self.input.len()));
        self.base += used as u64;
        out
    }
}

fn pcm16(samples: &[f32]) -> Vec<u8> {
    samples.iter().flat_map(|s| ((s.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gemini::tests::{fake_service, next_json, say};

    fn finals(events: &[ProviderEvent]) -> Vec<(&str, &str)> {
        events.iter().filter_map(|e| if let ProviderEvent::Final { source, translation, .. } = e { Some((source.as_str(), translation.as_str())) } else { None }).collect()
    }

    #[test]
    fn upsampling_keeps_the_level_and_makes_three_samples_for_two_across_chunks() {
        let mut upsample = Upsample::default();
        let out: Vec<f32> = (0..100).flat_map(|_| upsample.push(&[0.5; 7])).collect();
        assert!(out.iter().all(|s| (s - 0.5).abs() < 1e-6));
        assert!((1047..=1050).contains(&out.len()), "700 samples make about 1050, got {}", out.len());
        let mut ramp = Upsample::default();
        let out: Vec<f32> = [vec![0.0, 3.0], vec![6.0]].iter().flat_map(|c| ramp.push(c)).collect();
        assert_eq!(out, [0.0, 2.0, 4.0], "positions 0, 2/3 and 4/3");
    }

    #[test]
    fn translation_ends_a_line_at_each_finished_sentence_and_after_idle() {
        let now = Instant::now();
        let mut lines = Lines::default();
        lines.on_source("Hola a todos, bienvenidos", now);
        assert!(lines.idle_at.is_some_and(|at| at > Instant::now() + Duration::from_secs(4)), "an untranslated line waits for its translation");
        lines.on_output("Hello every", now);
        let shown = lines.on_output("one, wel", now);
        assert_eq!(shown, [ProviderEvent::Partial { source: "Hola a todos, bienvenidos".into(), translation: "Hello everyone, wel".into() }], "pieces join mid-word");
        lines.on_source(" al programa. Hoy vamos", now);
        assert!(finals(&lines.on_output("come to the show.", now)).is_empty(), "a sentence ends only when more text follows");
        let out = lines.on_output(" Today", now);
        assert_eq!(finals(&out), [("Hola a todos, bienvenidos al programa.", "Hello everyone, welcome to the show.")]);
        assert_eq!(out.last(), Some(&ProviderEvent::Partial { source: "Hoy vamos".into(), translation: "Today".into() }), "the next sentence's source moves on");
        lines.on_output(" we", now);
        assert_eq!(finals(&lines.finish(now)), [("Hoy vamos", "Today we")], "idle or Stop ends the open line");
        assert!(lines.finish(now).is_empty());
    }

    #[test]
    fn transcription_shows_turns_in_order_when_completions_arrive_out_of_order() {
        let now = Instant::now();
        let mut items = Items::default();
        assert_eq!(items.on_delta("a".into(), "Hola a", now), [ProviderEvent::Partial { source: "Hola a".into(), translation: String::new() }]);
        assert!(items.on_delta("b".into(), "Hoy", now).is_empty(), "a later turn waits");
        assert!(items.on_completed("b".into(), "Hoy vamos.", now).is_empty());
        let out = items.on_completed("a".into(), "Hola a todos.", now);
        assert_eq!(finals(&out), [("Hola a todos.", ""), ("Hoy vamos.", "")]);
        items.on_delta("c".into(), "Y", now);
        assert_eq!(finals(&items.finish(now)), [("Y", "")], "Stop keeps an unfinished turn");
    }

    fn provider(endpoint: String, target: Option<&str>) -> OpenAiRealtime {
        let config = EngineConfig::new("es", target.map(str::to_owned), Secret::new("secret-key"));
        OpenAiRealtime { endpoint, ..OpenAiRealtime::new(&config) }
    }

    #[tokio::test]
    async fn transcription_commits_each_activity_and_stop_waits_for_the_transcript() {
        let (endpoint, mut sockets) = fake_service().await;
        let connecting = tokio::spawn(async move { provider(endpoint, None).connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"type": "session.created"})).await;
        let update = next_json(&mut server).await;
        assert_eq!(update["session"]["type"], "transcription");
        assert_eq!(update["session"]["audio"]["input"]["transcription"], json!({"model": "gpt-live-transcribe", "delay": "low", "languages": ["es"]}));
        assert_eq!(update["session"]["audio"]["input"]["turn_detection"], Value::Null);
        say(&mut server, json!({"type": "session.updated"})).await;
        let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();

        audio.send((Instant::now(), vec![0.0; 1600])).await.unwrap(); // quiet: held back, never sent
        audio.send((Instant::now(), vec![0.1; 1600])).await.unwrap();
        let samples = |message: &Value| BASE64.decode(message["audio"].as_str().unwrap().as_bytes()).unwrap().len() / 2;
        let held = next_json(&mut server).await;
        assert_eq!((held["type"].as_str(), samples(&held)), (Some("input_audio_buffer.append"), 2399), "the held 100 ms opens the turn, at 24 kHz");
        assert_eq!(samples(&next_json(&mut server).await), 2400);
        say(&mut server, json!({"type": "conversation.item.input_audio_transcription.delta", "item_id": "i1", "delta": "Hola"})).await;
        assert_eq!(events.recv().await, Some(ProviderEvent::Partial { source: "Hola".into(), translation: String::new() }));
        drop(audio);
        assert_eq!(next_json(&mut server).await, json!({"type": "input_audio_buffer.commit"}));
        say(&mut server, json!({"type": "conversation.item.input_audio_transcription.completed", "item_id": "i1", "transcript": "Hola a todos."})).await;
        assert_eq!(finals(&[events.recv().await.unwrap()]), [("Hola a todos.", "")]);
        assert_eq!(events.recv().await, None);
    }

    #[tokio::test]
    async fn translation_streams_every_frame_and_stop_reads_until_closed() {
        let (endpoint, mut sockets) = fake_service().await;
        let connecting = tokio::spawn(async move { provider(endpoint, Some("en")).connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"type": "session.created"})).await;
        let update = next_json(&mut server).await;
        assert_eq!(update["session"]["audio"], json!({"input": {"transcription": {"model": "gpt-realtime-whisper"}}, "output": {"language": "en"}}));
        say(&mut server, json!({"type": "session.updated"})).await;
        let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();

        audio.send((Instant::now(), vec![0.0; 1600])).await.unwrap();
        assert_eq!(next_json(&mut server).await["type"], "session.input_audio_buffer.append", "silence is streamed too");
        say(&mut server, json!({"type": "session.output_transcript.delta", "delta": "Hello"})).await;
        assert_eq!(events.recv().await, Some(ProviderEvent::Partial { source: String::new(), translation: "Hello".into() }));
        drop(audio);
        assert_eq!(next_json(&mut server).await, json!({"type": "session.close"}));
        say(&mut server, json!({"type": "session.output_transcript.delta", "delta": " there."})).await;
        say(&mut server, json!({"type": "session.closed"})).await;
        assert_eq!(events.recv().await, Some(ProviderEvent::Partial { source: String::new(), translation: "Hello there.".into() }));
        assert_eq!(finals(&[events.recv().await.unwrap()]), [("", "Hello there.")], "words after Stop join the line");
        assert_eq!(events.recv().await, None);
    }

    #[tokio::test]
    async fn missing_transcript_cannot_block_every_later_caption() {
        let (endpoint, mut sockets) = fake_service().await;
        let connecting = tokio::spawn(async move { provider(endpoint, None).connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"type": "session.created"})).await;
        next_json(&mut server).await;
        say(&mut server, json!({"type": "session.updated"})).await;
        let ProviderConnection { audio: _audio, mut events } = connecting.await.unwrap().unwrap();
        say(&mut server, json!({"type": "input_audio_buffer.committed", "item_id": "missing"})).await;
        for i in 1..=MAX_QUEUED_COMMITS {
            say(&mut server, json!({"type": "conversation.item.input_audio_transcription.completed",
                "item_id": i.to_string(), "transcript": format!("Line {i}")})).await;
        }
        let mut out = Vec::new();
        while let Ok(Some(event)) = timeout(Duration::from_secs(1), events.recv()).await {
            out.push(event);
        }
        assert_eq!(finals(&out).len(), MAX_QUEUED_COMMITS, "keep every received line");
        assert!(matches!(out.last(), Some(ProviderEvent::Reconnect)));
    }

    /// Like Gemini, OpenAI speaks its translation, so fast speech can leave it far behind.
    #[tokio::test]
    async fn a_translation_far_behind_its_audio_asks_for_a_new_session() {
        let (endpoint, mut sockets) = fake_service().await;
        let connecting = tokio::spawn(async move { provider(endpoint, Some("en")).connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"type": "session.created"})).await;
        next_json(&mut server).await;
        say(&mut server, json!({"type": "session.updated"})).await;
        let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();

        // The source finishes a sentence right after its audio; its translation arrives 20 s of audio later.
        let t0 = Instant::now();
        audio.send((t0, vec![0.0; 1600])).await.unwrap();
        next_json(&mut server).await;
        say(&mut server, json!({"type": "session.input_transcript.delta", "delta": "Uno. Dos"})).await;
        assert_eq!(events.recv().await, Some(ProviderEvent::Partial { source: "Uno. Dos".into(), translation: String::new() }));
        audio.send((t0 + Duration::from_secs(20), vec![0.0; 1600])).await.unwrap();
        next_json(&mut server).await;
        say(&mut server, json!({"type": "session.output_transcript.delta", "delta": "One. Two"})).await;

        let mut out = Vec::new();
        while let Ok(Some(event)) = timeout(Duration::from_secs(2), events.recv()).await {
            out.push(event);
        }
        assert_eq!(finals(&out), [("Uno.", "One."), ("Dos", "Two")], "the open line is finished first");
        assert!(out.iter().any(|e| matches!(e, ProviderEvent::Warning(w) if w.contains("OpenAI translation fell 20 s behind"))), "{out:?}");
        assert_eq!(out.last(), Some(&ProviderEvent::Reconnect));
    }

    #[tokio::test]
    async fn an_error_during_setup_is_a_rejection_without_the_key() {
        let (endpoint, mut sockets) = fake_service().await;
        let connecting = tokio::spawn(async move { provider(endpoint, Some("en")).connect().await });
        let mut server = sockets.recv().await.unwrap();
        say(&mut server, json!({"type": "error", "error": {"message": "bad key secret-key"}})).await;
        assert!(matches!(connecting.await.unwrap(), Err(ProviderError::Rejected(m)) if m == "bad key ***"));
    }

    #[test]
    fn transcription_carries_incomplete_sentence_across_forced_cut_including_out_of_order() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);

        // In-order streaming: prompt partials across forced length cut + real span timing.
        let mut items = Items::default();
        items.on_activity_start(at(0));
        assert_eq!(items.on_delta("a".into(), "First. He dribbles", at(1)), [ProviderEvent::Partial { source: "First. He dribbles".into(), translation: String::new() }]);
        items.on_commit(ActivityEnd::Length, AudioSpan { start: at(0), end: at(30) });
        let done_a = items.on_completed("a".into(), "First. He dribbles", at(31));
        assert_eq!(finals(&done_a), [("First.", "")]);
        assert_eq!(done_a.last(), Some(&ProviderEvent::Partial { source: "He dribbles".into(), translation: String::new() }));
        let ProviderEvent::Final { start, end, .. } = done_a[0] else { panic!("{done_a:?}") };
        assert_eq!((start, end), (at(0), at(30)));

        items.on_activity_start(at(30));
        assert_eq!(
            items.on_delta("b".into(), "past two.", at(31)),
            [ProviderEvent::Partial { source: "He dribbles past two.".into(), translation: String::new() }]
        );
        items.on_commit(ActivityEnd::Pause, AudioSpan { start: at(30), end: at(34) });
        let done_b = items.on_completed("b".into(), "past two.", at(35));
        assert_eq!(finals(&done_b), [("He dribbles past two.", "")]);
        let ProviderEvent::Final { start, end, .. } = done_b[0] else { panic!("{done_b:?}") };
        assert_eq!((start, end), (at(30), at(34)));

        // Out-of-order completion: "b" finishes before "a", and "a" had no finished prefix.
        let mut items = Items::default();
        items.on_commit(ActivityEnd::Length, AudioSpan { start: at(0), end: at(30) });
        items.on_committed("a".into());
        items.on_commit(ActivityEnd::Pause, AudioSpan { start: at(30), end: at(33) });
        items.on_committed("b".into());
        assert!(items.on_completed("b".into(), "and scores!", at(34)).is_empty());
        let out = items.on_completed("a".into(), "He shoots", at(35));
        assert_eq!(finals(&out), [("He shoots and scores!", "")]);
        let ProviderEvent::Final { start, end, .. } = out[0] else { panic!("{out:?}") };
        assert_eq!((start, end), (at(0), at(33)));
    }

    #[test]
    fn transcription_does_not_merge_after_pause_or_post_cut_silence_and_bounds_commits() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);

        // 1. Natural pause without terminal punctuation never merges with resumed speech.
        let mut items = Items::default();
        items.on_commit(ActivityEnd::Pause, AudioSpan { start: at(1), end: at(3) });
        let out = items.on_completed("a".into(), "Hello everyone", at(10));
        assert_eq!(finals(&out), [("Hello everyone", "")]);
        let ProviderEvent::Final { start, end, .. } = out[0] else { panic!("{out:?}") };
        assert_eq!((start, end), (at(1), at(3)));
        assert_eq!(items.on_delta("b".into(), "Next topic", at(12)), [ProviderEvent::Partial { source: "Next topic".into(), translation: String::new() }]);

        // 2. Forced length cut followed by PauseReached BEFORE completion: upgrades to Pause.
        let mut items = Items::default();
        items.on_commit(ActivityEnd::Length, AudioSpan { start: at(0), end: at(30) });
        assert!(items.on_pause_reached(at(31)).is_empty());
        let out = items.on_completed("a".into(), "Trailing thought", at(32));
        assert_eq!(finals(&out), [("Trailing thought", "")]);

        // 3. Forced length cut followed by completion into carry, THEN PauseReached: flushes carry.
        let mut items = Items::default();
        items.on_commit(ActivityEnd::Length, AudioSpan { start: at(0), end: at(30) });
        assert!(finals(&items.on_completed("a".into(), "Carried thought", at(30))).is_empty());
        let flushed = items.on_pause_reached(at(31));
        assert_eq!(finals(&flushed), [("Carried thought", "")]);
        let ProviderEvent::Final { start, end, .. } = flushed[0] else { panic!("{flushed:?}") };
        assert_eq!((start, end), (at(0), at(30)));

        // 4. Queued commits remain bounded when the model sends no transcripts.
        let mut items = Items::default();
        for i in 0..(MAX_QUEUED_COMMITS + 4) as u64 {
            items.on_commit(ActivityEnd::Pause, AudioSpan { start: at(i), end: at(i + 1) });
        }
        assert_eq!(items.queued_commits.len(), MAX_QUEUED_COMMITS);
    }

    #[tokio::test]
    async fn transcription_loopback_uses_real_activity_timing_and_merges_length_cuts() {
        timeout(Duration::from_secs(2), async {
            let (endpoint, mut sockets) = fake_service().await;
            let connecting = tokio::spawn(async move { provider(endpoint, None).connect().await });
            let mut server = sockets.recv().await.unwrap();
            say(&mut server, json!({"type": "session.created"})).await;
            next_json(&mut server).await;
            say(&mut server, json!({"type": "session.updated"})).await;
            let ProviderConnection { audio, mut events } = connecting.await.unwrap().unwrap();

            let t0 = Instant::now();
            let ms = |n: u64| t0 + Duration::from_millis(n);
            // Turn 1: 200 ms quiet preroll, 1 s loud speech, 700 ms silence -> Pause commit with [200ms, 1200ms].
            audio.send((ms(0), vec![0.0; 200 * SAMPLE_RATE as usize / 1000])).await.unwrap();
            audio.send((ms(200), vec![0.2; SAMPLE_RATE as usize])).await.unwrap();
            audio.send((ms(1_200), vec![0.0; 700 * SAMPLE_RATE as usize / 1000])).await.unwrap();
            while next_json(&mut server).await["type"] != "input_audio_buffer.commit" {}
            say(&mut server, json!({"type": "input_audio_buffer.committed", "item_id": "i1"})).await;
            say(&mut server, json!({"type": "conversation.item.input_audio_transcription.completed", "item_id": "i1", "transcript": "Paused utterance"})).await;
            let turn1 = events.recv().await.unwrap();
            assert_eq!(finals(std::slice::from_ref(&turn1)), [("Paused utterance", "")]);
            let ProviderEvent::Final { start, end, .. } = turn1 else { panic!("{turn1:?}") };
            assert_eq!((start, end), (ms(200), ms(1_200)), "uses real speech bounds without preroll or trailing silence");

            // Turn 2 + 3: 30 s forced length cut ("He shoots") followed immediately by continuation ("and scores.") + Stop.
            audio.send((ms(5_000), vec![0.2; 30 * SAMPLE_RATE as usize])).await.unwrap();
            while next_json(&mut server).await["type"] != "input_audio_buffer.commit" {}
            audio.send((ms(35_000), vec![0.2; SAMPLE_RATE as usize])).await.unwrap();
            drop(audio);
            while next_json(&mut server).await["type"] != "input_audio_buffer.commit" {}
            say(&mut server, json!({"type": "input_audio_buffer.committed", "item_id": "i2"})).await;
            say(&mut server, json!({"type": "input_audio_buffer.committed", "item_id": "i3"})).await;
            say(&mut server, json!({"type": "conversation.item.input_audio_transcription.completed", "item_id": "i2", "transcript": "He shoots"})).await;
            say(&mut server, json!({"type": "conversation.item.input_audio_transcription.completed", "item_id": "i3", "transcript": "and scores."})).await;

            let mut seen = Vec::new();
            while let Some(event) = events.recv().await {
                seen.push(event);
            }
            assert_eq!(finals(&seen), [("He shoots and scores.", "")]);
            let ProviderEvent::Final { start, end, .. } = seen.iter().find(|e| matches!(e, ProviderEvent::Final { .. })).unwrap() else { unreachable!() };
            assert_eq!((*start, *end), (ms(5_000), ms(36_000)));
        })
        .await
        .expect("OpenAI transcription loopback timed out");
    }
}
