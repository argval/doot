//! doot-ffi: the UniFFI boundary between the Swift app and doot-core.
//! Swift gets `Engine`, `EngineSettings`, `HostedEngine`, `HostedSettings`, the
//! `CaptionListener` protocol, the core event types, and the History functions. Everything that crosses in is
//! checked here first.

use doot_core::history::{self, ExportFormat, HistorySegment, HistorySession, HistorySummary};
use doot_core::config::Service;
use doot_core::{AccountProblem, CaptionEvent, EngineConfig, Secret, TranslationStatus};
use std::path::{Path, PathBuf};
use std::sync::Arc;

uniffi::setup_scaffolding!();

// ---------- core types, re-exported as-is ----------

#[uniffi::remote(Enum)]
pub enum TranslationStatus {
    Tentative,
    Final,
    Unavailable,
}

/// Why the Doot relay stopped captions for this account. The app asks the user to act.
#[uniffi::remote(Enum)]
pub enum AccountProblem {
    SignInNeeded,
    NoPlan,
    MinutesUsedUp,
    Replaced,
}

#[uniffi::remote(Enum)]
pub enum CaptionEvent {
    /// `committed` + `tentative` is the shown source text. `committed` only grows until SourceFinal.
    SourcePartial { segment: u64, committed: String, tentative: String },
    /// The text can be empty when the service returned a translation without a transcript.
    SourceFinal { segment: u64, text: String },
    Translation { segment: u64, committed: String, tentative: String, status: TranslationStatus, revision: u32 },
    /// Who spoke a finished segment, counted from 1. Sent after its final events, when known.
    Speaker { segment: u64, speaker: u8 },
    /// Replace one finished caption in place. The same parts are saved in History.
    SpeakerLayout { segment: u64, parts: Vec<HistorySegment> },
    /// The program name learning guessed (or the hint) and how many names it holds.
    Context { title: String, names: u32 },
    Status { message: String },
    Error { message: String },
    /// Relay mode only: the relay refused the account. Captions stopped and do not reconnect.
    Account { problem: AccountProblem },
}

#[uniffi::remote(Enum)]
pub enum ExportFormat {
    Txt,
    Srt,
    Vtt,
    Json,
}

#[uniffi::remote(Record)]
pub struct HistorySegment {
    pub source: String,
    pub text: String,
    pub start_ms: u64,
    pub end_ms: u64,
    pub speaker: Option<u8>,
    pub overlapping: bool,
}

#[uniffi::remote(Record)]
pub struct HistorySummary {
    pub id: String,
    pub title: String,
    pub src_lang: String,
    pub dst_lang: Option<String>,
    pub started_at_ms: u64,
    pub segment_count: u32,
    pub preview: String,
}

#[uniffi::remote(Record)]
pub struct HistorySession {
    pub summary: HistorySummary,
    pub segments: Vec<HistorySegment>,
}

/// Implemented in Swift. Called in event order. `Engine` calls it on an engine thread:
/// hop to the main actor before touching UI state, and never call `Engine.stop` inline.
/// `HostedEngine` calls it on the thread that made the call (see `HostedEngine`).
#[uniffi::export(with_foreign)]
pub trait CaptionListener: Send + Sync {
    fn on_event(&self, event: CaptionEvent);
}

/// Adapts the foreign listener to the core trait.
struct Forward(Arc<dyn CaptionListener>);

impl doot_core::CaptionListener for Forward {
    fn on_event(&self, event: CaptionEvent) {
        self.0.on_event(event);
    }
}

/// The `Status` message that reports an open speech-service session.
#[uniffi::export]
pub fn connected_status() -> String {
    doot_core::CONNECTED.into()
}

/// False for a source language that needs translation on (Transcribe Live does not list it).
/// Whether Sarvam can recognize this source language ("auto" included).
#[uniffi::export]
pub fn sarvam_speech_supports(language: String) -> bool {
    doot_core::sarvam::speech_supports(&language)
}

/// Whether Sarvam can translate speech in `source` to `target`.
#[uniffi::export]
pub fn sarvam_translation_supports(source: String, target: String) -> bool {
    doot_core::sarvam::translation_supports(&source, &target)
}

#[uniffi::export]
pub fn transcribe_live_supports(language: String) -> bool {
    doot_core::gemini::transcribe_live_supports(&language)
}

// ---------- settings ----------

/// What the app can set. No `Debug`: this record holds the API key.
/// The cloud speech service (the core's `Service`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SpeechService {
    Gemini,
    Sarvam,
    OpenAi,
}

#[derive(Clone, uniffi::Record)]
pub struct EngineSettings {
    pub src_lang: String,
    /// `None` = transcription only.
    pub dst_lang: Option<String>,
    /// The key of `service`.
    pub api_key: String,
    pub service: SpeechService,
    /// Folder for saved sessions. `None` = do not save this session.
    pub history_dir: Option<String>,
    /// "What's playing?": a show, film, or match name. Helps Gemini spell names.
    #[uniffi(default)]
    pub context_hint: Option<String>,
    /// Replaces the default Gemini model. `None`, empty, or blank = the default.
    #[uniffi(default)]
    pub model: Option<String>,
    /// Stop sending audio after about 2 s of digital silence; resume when sound returns.
    #[uniffi(default = false)]
    pub silence_gate: bool,
    /// Gemini key for context learning. `None` or blank = no learning.
    #[uniffi(default)]
    pub context_key: Option<String>,
    /// The app runs a speaker model (`add_speaker`, `speakers_covered`). Finished captions then
    /// wait up to 4 s after their audio for a speaker before they are saved.
    #[uniffi(default = false)]
    pub speaker_labels: bool,
    /// Names and terms the user knows are spelled right. Cleaned, not rejected: see `clean_glossary`.
    #[uniffi(default)]
    pub glossary: Vec<String>,
    /// Name learning looks names up with Google Search. Needs `context_key`; Google bills each search.
    #[uniffi(default = false)]
    pub name_search: bool,
    /// Base URL of the Doot relay. With it, `api_key` and `context_key` hold the Doot session token.
    /// `https`, or `http` for localhost only. `None` or blank = direct to the provider.
    #[uniffi(default)]
    pub relay_url: Option<String>,
}

/// A key goes into a header or URL: visible ASCII only.
fn check_key(field: &str, key: &str) -> Result<(), EngineError> {
    if key.is_empty() || !key.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(invalid(format!("{field} must be non-empty with no spaces or control characters")));
    }
    Ok(())
}

/// Messages name the bad field, never its value, so keys cannot leak into logs.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    #[error("invalid setting: {message}")]
    InvalidSettings { message: String },
    #[error("invalid audio: {message}")]
    InvalidAudio { message: String },
    #[error("engine failed to start: {message}")]
    Start { message: String },
}

fn invalid(message: String) -> EngineError {
    EngineError::InvalidSettings { message }
}

/// Language code: "auto" or a short code such as "en", "pt-BR".
fn check_lang(field: &str, value: &str) -> Result<(), EngineError> {
    let ok = !value.is_empty() && value.len() <= 35 && value.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    if ok { Ok(()) } else { Err(invalid(format!("{field} must be a language code like \"en\" or \"auto\""))) }
}

/// Longest hint accepted before it is cut to the core's 80 characters (doot-legacy's limit).
const MAX_HINT_CHARS: usize = 200;
/// Longest model name accepted.
const MAX_MODEL_CHARS: usize = 100;
/// Most glossary text accepted before it is cleaned to 50 terms of 2 to 48 characters.
const MAX_GLOSSARY_CHARS: usize = 10_000;

/// History lives in a folder the app names with an absolute path.
fn check_dir(dir: &str) -> Option<&Path> {
    Some(Path::new(dir)).filter(|path| path.is_absolute() && !dir.contains('\0'))
}

/// Trims and checks the languages and the History folder. A blank target is `None`.
fn check_common(src_lang: &str, dst_lang: Option<String>, history_dir: Option<&str>) -> Result<(String, Option<String>, Option<PathBuf>), EngineError> {
    let src_lang = src_lang.trim().to_owned();
    let dst_lang = dst_lang.map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
    check_lang("src_lang", &src_lang)?;
    if let Some(dst) = &dst_lang {
        check_lang("dst_lang", dst)?;
    }
    let history_dir = match history_dir {
        Some(dir) => Some(check_dir(dir).map(PathBuf::from).ok_or_else(|| invalid("history_dir must be an absolute path".into()))?),
        None => None,
    };
    Ok((src_lang, dst_lang, history_dir))
}

impl EngineSettings {
    fn into_config(self) -> Result<EngineConfig, EngineError> {
        let (src_lang, dst_lang, history_dir) = check_common(&self.src_lang, self.dst_lang, self.history_dir.as_deref())?;
        check_key("api_key", &self.api_key)?;
        let context_key = self.context_key.map(|k| k.trim().to_owned()).filter(|k| !k.is_empty());
        if let Some(key) = &context_key {
            check_key("context_key", key)?;
        }
        let hint = self.context_hint.unwrap_or_default();
        if hint.chars().count() > MAX_HINT_CHARS || hint.chars().any(|c| c.is_control() && !c.is_whitespace()) {
            return Err(invalid(format!("context_hint must be at most {MAX_HINT_CHARS} characters of text")));
        }
        // As with the hint: control characters and absurd sizes are rejected; other input is
        // cleaned (terms out of 2 to 48 characters, repeats, and terms after the 50th are dropped).
        let glossary_chars: usize = self.glossary.iter().map(|term| term.chars().count()).sum();
        if glossary_chars > MAX_GLOSSARY_CHARS || self.glossary.iter().flat_map(|term| term.chars()).any(|c| c.is_control() && !c.is_whitespace()) {
            return Err(invalid(format!("glossary must be at most {MAX_GLOSSARY_CHARS} characters of text")));
        }
        let relay = match self.relay_url.map(|url| url.trim().to_owned()).filter(|url| !url.is_empty()) {
            Some(url) => Some(doot_core::relay::check_url(&url).ok_or_else(|| invalid("relay_url must be an https URL (http only for localhost) with no query, fragment, or credentials".into()))?),
            None => None,
        };
        let model = self.model.map(|m| m.trim().to_owned()).filter(|m| !m.is_empty());
        if let Some(m) = &model
            && (m.chars().count() > MAX_MODEL_CHARS || m.chars().any(char::is_control))
        {
            return Err(invalid(format!("model must be at most {MAX_MODEL_CHARS} characters with no control characters")));
        }
        let mut config = EngineConfig::new(src_lang, dst_lang, Secret::new(self.api_key));
        config.history_dir = history_dir;
        config.context_hint = doot_core::config::normalize_hint(&hint);
        config.model = model;
        config.silence_gate = self.silence_gate;
        config.service = match self.service {
            SpeechService::Gemini => Service::Gemini,
            SpeechService::Sarvam => Service::Sarvam,
            SpeechService::OpenAi => Service::OpenAi,
        };
        config.context_key = context_key.map(Secret::new);
        config.speaker_labels = self.speaker_labels;
        config.glossary = doot_core::config::clean_glossary(&self.glossary);
        config.name_search = self.name_search && config.context_key.is_some();
        config.relay = relay;
        Ok(config)
    }
}

// ---------- engine ----------

/// Highest input rate accepted; larger values would only build huge resamplers.
const MAX_SAMPLE_RATE: u32 = 384_000;

#[derive(uniffi::Object)]
pub struct Engine {
    inner: Arc<doot_core::Engine>,
}

#[uniffi::export]
impl Engine {
    /// Checks the settings and starts the pipeline. Events go to `listener`.
    #[uniffi::constructor]
    pub fn new(settings: EngineSettings, listener: Arc<dyn CaptionListener>) -> Result<Arc<Self>, EngineError> {
        let config = settings.into_config()?;
        let inner = doot_core::Engine::new(config, Arc::new(Forward(listener))).map_err(|e| EngineError::Start { message: e.to_string() })?;
        Ok(Arc::new(Self { inner: Arc::new(inner) }))
    }

    /// Mono f32 samples at the device rate. Never blocks. Rejects NaN/inf
    /// samples and rates outside 1..=384000 Hz instead of passing them on.
    pub fn push_audio(&self, samples: Vec<f32>, sample_rate: u32) -> Result<(), EngineError> {
        self.push_captured_audio(samples, sample_rate, 0)
    }

    /// For live capture the host knows the age of the first sample, in nanoseconds.
    pub fn push_captured_audio(&self, samples: Vec<f32>, sample_rate: u32, age_ns: u64) -> Result<(), EngineError> {
        if sample_rate == 0 || sample_rate > MAX_SAMPLE_RATE {
            return Err(EngineError::InvalidAudio { message: format!("sample rate {sample_rate} Hz is out of range") });
        }
        if !samples.iter().all(|s| s.is_finite()) {
            return Err(EngineError::InvalidAudio { message: "samples must be finite".into() });
        }
        self.inner.push_captured_audio(samples, sample_rate, std::time::Duration::from_nanos(age_ns));
        Ok(())
    }

    pub fn send_delays_ms(&self) -> Vec<u64> {
        self.inner.send_delays_ms()
    }

    /// Pauses or resumes sending audio. On pause the open caption gets its last words
    /// and is saved, as on Stop. Audio pushed while paused is dropped. Never blocks;
    /// safe to call repeatedly and after `stop`.
    pub fn set_paused(&self, paused: bool) {
        self.inner.set_paused(paused);
    }

    /// Seconds of audio sent to Gemini since start, across reconnects: what is billed.
    pub fn sent_audio_seconds(&self) -> f64 {
        self.inner.sent_audio_seconds()
    }

    /// A sound cue such as "[applause]" at the current audio time. It does not touch the
    /// open caption. Never blocks; works while paused. Ignored after `stop`.
    pub fn add_cue(&self, text: String) {
        self.inner.add_cue(text);
    }

    /// A span where one speaker talked, from the app's speaker model. `speaker` counts from 1.
    /// Times count back from now. Spans can divide a finished caption.
    /// Never blocks. Ignored after `stop`.
    pub fn add_speaker(&self, speaker: u8, start_ago_ms: u32, end_ago_ms: u32) {
        self.inner.add_speaker(speaker, start_ago_ms, end_ago_ms);
    }

    /// The speaker model has reported every turn up to `covered_ago_ms` ago. Finished captions
    /// that end before then get their speaker now. Never blocks. Ignored after `stop`.
    pub fn speakers_covered(&self, covered_ago_ms: u32) {
        self.inner.speakers_covered(covered_ago_ms);
    }

    /// Stops the pipeline (blocks up to 4 s). The open caption gets its last
    /// words, then is finished and saved. Safe to call twice. Called from inside `on_event` it cannot
    /// block the engine's own thread, so it stops on a helper thread and returns at once.
    pub fn stop(&self) {
        stop_off_runtime(&self.inner);
    }
}

impl Drop for Engine {
    /// The core `Drop` stops too, but would panic on an engine thread (Swift
    /// releasing the last reference inside `on_event`), so route it here.
    fn drop(&mut self) {
        stop_off_runtime(&self.inner);
    }
}

fn stop_off_runtime(engine: &Arc<doot_core::Engine>) {
    if tokio::runtime::Handle::try_current().is_ok() {
        let engine = engine.clone();
        std::thread::spawn(move || engine.stop());
    } else {
        engine.stop();
    }
}

// ---------- hosted captions ----------

/// Settings for captions the app makes itself (Apple speech, file import).
#[derive(Clone, uniffi::Record)]
pub struct HostedSettings {
    /// A language code. "auto" is not allowed: the app knows the language.
    pub src_lang: String,
    /// `None` = transcription only. A target equal to the source also means transcription only.
    pub dst_lang: Option<String>,
    /// Folder for saved sessions. `None` = do not save this session.
    pub history_dir: Option<String>,
    #[uniffi(default = false)]
    pub speaker_labels: bool,
}

/// Gives text the app made the same segment IDs, events, and History as Gemini
/// captions. Calls are cheap, never block for long, and may come from any thread.
/// Events go to the listener on the calling thread, in call order, before or soon
/// after the call returns. The listener may call back in, `stop` included.
#[derive(uniffi::Object)]
pub struct HostedEngine {
    inner: doot_core::hosted::HostedEngine,
}

#[uniffi::export]
impl HostedEngine {
    #[uniffi::constructor]
    pub fn new(settings: HostedSettings, listener: Arc<dyn CaptionListener>) -> Result<Arc<Self>, EngineError> {
        let (src_lang, dst_lang, history_dir) = check_common(&settings.src_lang, settings.dst_lang, settings.history_dir.as_deref())?;
        if src_lang.eq_ignore_ascii_case("auto") {
            return Err(invalid("src_lang must be a language code like \"en\", not \"auto\"".into()));
        }
        let inner = doot_core::hosted::HostedEngine::new(&src_lang, dst_lang, history_dir, settings.speaker_labels, Arc::new(Forward(listener)));
        Ok(Arc::new(Self { inner }))
    }

    /// Whole text of the open caption so far. Empty `translation` = none yet.
    pub fn partial(&self, source: String, translation: String) {
        self.inner.partial(&source, &translation);
    }

    /// Finishes the open caption. Times are audio positions in ms from the session start.
    pub fn finish(&self, source: String, translation: String, start_ms: u64, end_ms: u64) {
        self.inner.finish(&source, &translation, start_ms, end_ms);
    }

    /// Closes the source while its translation runs.
    pub fn translation_pending(&self, source: String, start_ms: u64, end_ms: u64) {
        self.inner.translation_pending(&source, start_ms, end_ms);
    }

    /// Resolves the oldest pending source. An empty result clears its draft.
    pub fn translation_ready(&self, translation: String) {
        self.inner.translation_ready(&translation);
    }

    /// Apple reports positions on the same timeline as SpeechTranscriber.
    pub fn add_speaker(&self, speaker: u8, start_ms: u64, end_ms: u64) {
        self.inner.add_speaker(speaker, start_ms, end_ms);
    }

    pub fn speakers_covered(&self, through_ms: u64) {
        self.inner.speakers_covered(through_ms);
    }

    pub fn speaker_detection_stopped(&self) {
        self.inner.speaker_detection_stopped();
    }

    /// A sound cue such as "[applause]" at an audio position.
    pub fn add_cue(&self, text: String, at_ms: u64) {
        self.inner.add_cue(&text, at_ms);
    }

    /// Finishes nothing by itself: the host calls `finish` for an open caption first.
    /// Closes History. Safe to call twice.
    pub fn stop(&self) {
        self.inner.stop();
    }
}

// ---------- History ----------
// These read and write files. Call them off the main thread.

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum HistoryError {
    #[error("The session was not found.")]
    NotFound,
    #[error("{message}")]
    Invalid { message: String },
    #[error("History storage failed: {message}")]
    Storage { message: String },
}

impl From<history::HistoryError> for HistoryError {
    fn from(error: history::HistoryError) -> Self {
        match error {
            history::HistoryError::NotFound => Self::NotFound,
            history::HistoryError::Invalid(message) => Self::Invalid { message },
            history::HistoryError::Io(e) => Self::Storage { message: e.to_string() },
        }
    }
}

fn history_dir(dir: &str) -> Result<&Path, HistoryError> {
    check_dir(dir).ok_or_else(|| HistoryError::Invalid { message: "The History folder must be an absolute path.".into() })
}

/// Saved sessions, newest first. A non-empty `query` filters by title, language code, and caption text.
#[uniffi::export]
pub fn history_list(dir: String, query: String) -> Result<Vec<HistorySummary>, HistoryError> {
    Ok(history::list(history_dir(&dir)?, &query)?)
}

#[uniffi::export]
pub fn history_load(dir: String, id: String) -> Result<HistorySession, HistoryError> {
    Ok(history::load(history_dir(&dir)?, &id)?)
}

/// Sets the session name (at most 120 characters). An empty name clears it.
#[uniffi::export]
pub fn history_rename(dir: String, id: String, title: String) -> Result<(), HistoryError> {
    Ok(history::rename(history_dir(&dir)?, &id, &title)?)
}

#[uniffi::export]
pub fn history_delete(dir: String, id: String) -> Result<(), HistoryError> {
    Ok(history::delete(history_dir(&dir)?, &id)?)
}

/// Deletes sessions that started more than `max_age_days` days ago and returns
/// how many it deleted. 0 deletes nothing. A missing folder returns 0.
#[uniffi::export]
pub fn history_prune(dir: String, max_age_days: u32) -> Result<u32, HistoryError> {
    Ok(history::prune(history_dir(&dir)?, max_age_days, history::now_ms())?)
}

/// The session as text in the given format, for the app to save.
#[uniffi::export]
pub fn history_export(dir: String, id: String, format: ExportFormat) -> Result<String, HistoryError> {
    Ok(history::export(&history::load(history_dir(&dir)?, &id)?, format))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    fn settings() -> EngineSettings {
        EngineSettings { src_lang: " es ".into(), dst_lang: Some("en".into()), api_key: "gemini-secret-key".into(), service: SpeechService::Gemini, history_dir: Some("/tmp/doot-history".into()), context_hint: Some(" El\n Clásico ".into()), model: None, silence_gate: false, context_key: None, speaker_labels: true, glossary: Vec::new(), name_search: false, relay_url: None }
    }

    #[test]
    fn valid_settings_map_to_the_core_config() {
        let config = settings().into_config().unwrap();
        assert_eq!((config.src_lang.as_str(), config.dst_lang.as_deref()), ("es", Some("en")));
        assert_eq!(config.api_key.expose(), "gemini-secret-key");
        assert_eq!(config.history_dir.as_deref(), Some(Path::new("/tmp/doot-history")));
        assert_eq!(config.model, None, "the provider default model is kept");
        assert_eq!(config.context_hint, "El Clásico");
        assert!(!config.silence_gate);
        assert!(config.speaker_labels);

        let custom = EngineSettings { model: Some(" gemini-x ".into()), silence_gate: true, ..settings() }.into_config().unwrap();
        assert_eq!((custom.model.as_deref(), custom.silence_gate), (Some("gemini-x"), true));
        assert_eq!(EngineSettings { model: Some(" \t ".into()), ..settings() }.into_config().unwrap().model, None, "a blank model is the default");

        let plain = EngineSettings { dst_lang: Some("  ".into()), history_dir: None, ..settings() }.into_config().unwrap();
        assert_eq!((plain.dst_lang, plain.history_dir), (None, None), "a blank target means transcription only");
        assert_eq!((config.service, config.context_key.is_none()), (Service::Gemini, true), "no context learning by default");

        let sarvam = EngineSettings { service: SpeechService::Sarvam, context_key: Some(" gemini-key ".into()), ..settings() }.into_config().unwrap();
        assert_eq!((sarvam.service, sarvam.context_key.map(|k| k.expose().to_owned()).as_deref()), (Service::Sarvam, Some("gemini-key")));
        let openai = EngineSettings { service: SpeechService::OpenAi, api_key: "openai-key".into(), ..settings() }.into_config().unwrap();
        assert_eq!((openai.service, openai.api_key.expose()), (Service::OpenAi, "openai-key"));
        assert!(EngineSettings { context_key: Some("  ".into()), ..settings() }.into_config().unwrap().context_key.is_none(), "a blank key turns learning off");
    }

    #[test]
    fn the_glossary_is_cleaned_and_search_needs_learning() {
        let mut terms: Vec<String> = [" Kylian \t Mbappé ", "", "x", "KYLIAN MBAPPÉ", &"y".repeat(49), "Vinícius"].map(String::from).to_vec();
        terms.extend((0..60).map(|i| format!("Term {i}")));
        let config = EngineSettings { glossary: terms, name_search: true, ..settings() }.into_config().unwrap();
        assert_eq!(&config.glossary[..3], ["Kylian Mbappé", "Vinícius", "Term 0"]);
        assert_eq!((config.glossary.len(), config.glossary.last().unwrap().as_str()), (50, "Term 47"), "at most 50 terms");
        assert!(!config.name_search, "no learning key: no search");
        let search = EngineSettings { context_key: Some("gemini-key".into()), name_search: true, ..settings() }.into_config().unwrap();
        assert!(search.name_search);
        assert!(!settings().into_config().unwrap().name_search, "off by default");
    }

    #[test]
    fn bad_settings_are_rejected_without_leaking_the_key() {
        let cases: [fn(&mut EngineSettings); 15] = [
            |s| s.api_key = "gemini-secret key".into(),
            |s| s.api_key = "gemini-secret-key\n".into(),
            |s| s.src_lang = "".into(),
            |s| s.dst_lang = Some("en/../x".into()),
            |s| s.history_dir = Some("relative/gemini-secret-key".into()),
            |s| s.context_hint = Some("gemini-secret\u{0}".into()),
            |s| s.context_hint = Some("gemini-secret".repeat(20)),
            |s| s.model = Some("gemini-secret\u{7}".into()),
            |s| s.model = Some("gemini-secret".repeat(10)),
            |s| s.context_key = Some("gemini-secret key".into()),
            |s| s.glossary = vec!["gemini-secret\u{7}".into()],
            |s| s.glossary = vec!["gemini-secret".repeat(800)],
            |s| s.relay_url = Some("http://gemini-secret.example.com".into()),
            |s| s.relay_url = Some("https://api.example.com/?gemini-secret".into()),
            |s| s.relay_url = Some("https://gemini-secret@api.example.com".into()),
        ];
        for edit in cases {
            let mut s = settings();
            edit(&mut s);
            let message = match s.into_config() {
                Err(e) => e.to_string(),
                Ok(_) => panic!("expected invalid settings"),
            };
            assert!(message.starts_with("invalid setting"), "{message}");
            assert!(!message.contains("secret"), "message leaks a value: {message}");
        }
    }

    #[test]
    fn the_relay_url_is_checked_and_trimmed() {
        let relay = |url: &str| EngineSettings { relay_url: Some(url.into()), ..settings() }.into_config().map(|c| c.relay);
        assert_eq!(relay(" https://api.example.com/ ").unwrap().as_deref(), Some("https://api.example.com"));
        assert_eq!(relay("http://localhost:8787/").unwrap().as_deref(), Some("http://localhost:8787"));
        assert_eq!(relay("http://127.0.0.1:8787").unwrap().as_deref(), Some("http://127.0.0.1:8787"));
        assert_eq!(relay("  ").unwrap(), None, "blank means direct");
        assert_eq!(settings().into_config().unwrap().relay, None, "direct by default");
        for bad in ["api.example.com", "http://api.example.com", "wss://api.example.com", "https://api.example.com/#x", "https://u:p@api.example.com"] {
            assert!(matches!(relay(bad), Err(EngineError::InvalidSettings { .. })), "{bad}");
        }
    }

    #[test]
    fn history_calls_check_the_folder_and_the_id() {
        assert!(matches!(history_list("relative".into(), String::new()), Err(HistoryError::Invalid { .. })));
        let dir = std::env::temp_dir().join(format!("doot-ffi-history-{}", std::process::id())).to_string_lossy().into_owned();
        assert_eq!(history_list(dir.clone(), String::new()).unwrap(), Vec::new(), "a missing folder is an empty History");
        assert!(matches!(history_load(dir.clone(), "../x".into()), Err(HistoryError::Invalid { .. })));
        assert!(matches!(history_export(dir.clone(), "1".into(), ExportFormat::Srt), Err(HistoryError::NotFound)));
        assert!(matches!(history_delete(dir.clone(), "1".into()), Err(HistoryError::NotFound)));
        assert_eq!(history_prune(dir, 30).unwrap(), 0, "a missing folder has nothing to prune");
        assert!(matches!(history_prune("relative".into(), 30), Err(HistoryError::Invalid { .. })));
    }

    #[test]
    fn hosted_settings_are_checked() {
        let ok = HostedSettings { src_lang: " en ".into(), dst_lang: Some("EN".into()), history_dir: None, speaker_labels: false };
        let rec = Arc::new(Recorder(Mutex::new(Vec::new())));
        let hosted = HostedEngine::new(ok.clone(), rec.clone()).unwrap();
        hosted.finish("Hello.".into(), String::new(), 0, 1);
        assert_eq!(*rec.0.lock().unwrap(), vec![CaptionEvent::SourceFinal { segment: 1, text: "Hello.".into() }], "a target equal to the source: transcription only");
        let cases: [fn(&mut HostedSettings); 4] = [
            |s| s.src_lang = "auto".into(),
            |s| s.src_lang = "".into(),
            |s| s.dst_lang = Some("en/../x".into()),
            |s| s.history_dir = Some("relative".into()),
        ];
        for edit in cases {
            let mut s = ok.clone();
            edit(&mut s);
            assert!(matches!(HostedEngine::new(s, rec.clone()), Err(EngineError::InvalidSettings { .. })));
        }
    }

    struct Recorder(Mutex<Vec<CaptionEvent>>);

    impl CaptionListener for Recorder {
        fn on_event(&self, event: CaptionEvent) {
            self.0.lock().unwrap().push(event);
        }
    }

    #[test]
    fn forward_passes_events_through_unchanged() {
        let rec = Arc::new(Recorder(Mutex::new(Vec::new())));
        let fwd = Forward(rec.clone());
        let event = CaptionEvent::Translation { segment: 7, committed: String::new(), tentative: "Hallo Welt".into(), status: TranslationStatus::Tentative, revision: 3 };
        doot_core::CaptionListener::on_event(&fwd, event.clone());
        assert_eq!(*rec.0.lock().unwrap(), vec![event]);
    }
}
