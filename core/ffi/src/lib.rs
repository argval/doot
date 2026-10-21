//! doot-ffi: the UniFFI boundary between the Swift app and doot-core.
//! Swift gets `Engine`, `EngineSettings`, the `CaptionListener` protocol and the
//! core event types. Everything that crosses in is checked here first.

use doot_core::{CaptionEvent, EngineConfig, Secret, TranslationStatus};
use std::sync::Arc;
use std::time::Duration;

uniffi::setup_scaffolding!();

// ---------- core event types, re-exported as-is ----------

#[uniffi::remote(Enum)]
pub enum TranslationStatus {
    Tentative,
    Committed,
    Final,
}

#[uniffi::remote(Enum)]
pub enum CaptionEvent {
    SourcePartial { segment: u64, text: String },
    SourceFinal { segment: u64, text: String },
    Translation { segment: u64, committed: String, tentative: String, status: TranslationStatus, revision: u32 },
    Status { message: String },
    Error { message: String },
}

/// Implemented in Swift. Called on an engine thread, in event order: hop to
/// the main actor before touching UI state, and never call `Engine.stop` inline.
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

// ---------- settings ----------

/// What the app can set. Every other tunable keeps its `EngineConfig` default.
/// No `Debug`: this record holds API keys.
#[derive(Clone, uniffi::Record)]
pub struct EngineSettings {
    pub src_lang: String,
    pub dst_lang: Option<String>,
    pub asr_api_key: String,
    pub asr_model: String,
    pub llm_api_key: String,
    pub llm_base_url: String,
    pub llm_tentative_model: String,
    pub llm_final_model: String,
    pub llm_reasoning_effort: Option<String>,
    pub translate_partials: bool,
    pub glossary: String,
    pub max_segment_ms: u32,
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

/// Keys and model names go into HTTP headers and URLs: visible ASCII only.
fn check_token(field: &str, value: &str) -> Result<(), EngineError> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(invalid(format!("{field} must be non-empty with no spaces or control characters")));
    }
    Ok(())
}

/// HTTPS anywhere; plain HTTP only to this machine (local LLM servers), so a
/// key is never sent unencrypted over the network.
fn check_base_url(value: &str) -> Result<(), EngineError> {
    let ok = url::Url::parse(value).is_ok_and(|url| {
        url.host_str().is_some() && url.username().is_empty() && url.password().is_none()
            && url.query().is_none() && url.fragment().is_none()
            && (url.scheme() == "https" || (url.scheme() == "http"
                && matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"))))
    });
    if ok && value.bytes().all(|b| b.is_ascii_graphic()) {
        Ok(())
    } else {
        Err(invalid("llm_base_url must be an https:// URL without credentials, query, or fragment (http:// only for localhost)".into()))
    }
}

/// Empty text fields in the app mean "not set".
fn optional(value: Option<String>) -> Option<String> {
    value.map(|v| v.trim().to_owned()).filter(|v| !v.is_empty())
}

impl EngineSettings {
    fn into_config(self) -> Result<EngineConfig, EngineError> {
        let src_lang = self.src_lang.trim().to_owned();
        let dst_lang = optional(self.dst_lang);
        let effort = optional(self.llm_reasoning_effort);
        check_lang("src_lang", &src_lang)?;
        if let Some(dst) = &dst_lang {
            check_lang("dst_lang", dst)?;
        }
        if self.glossary.len() > 16_384 {
            return Err(invalid("glossary must be at most 16384 UTF-8 bytes".into()));
        }
        if !(1_000..=60_000).contains(&self.max_segment_ms) {
            return Err(invalid("max_segment_ms must be between 1000 and 60000 milliseconds".into()));
        }
        check_token("asr_api_key", &self.asr_api_key)?;
        check_token("asr_model", &self.asr_model)?;
        if dst_lang.is_some() {
            check_token("llm_api_key", &self.llm_api_key)?;
            check_base_url(&self.llm_base_url)?;
            check_token("llm_tentative_model", &self.llm_tentative_model)?;
            check_token("llm_final_model", &self.llm_final_model)?;
            if let Some(e) = &effort {
                check_token("llm_reasoning_effort", e)?;
            }
        }

        let mut cfg = EngineConfig::new(
            src_lang,
            dst_lang,
            Secret::new(self.asr_api_key),
            Secret::new(self.llm_api_key),
            self.llm_tentative_model,
            self.llm_final_model,
        );
        cfg.asr_model = self.asr_model;
        cfg.llm_base_url = self.llm_base_url;
        cfg.llm_reasoning_effort = effort;
        cfg.translate_partials = self.translate_partials;
        cfg.glossary = self.glossary;
        cfg.max_segment = Duration::from_millis(u64::from(self.max_segment_ms));
        Ok(cfg)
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
        let inner = doot_core::Engine::new(config, Arc::new(Forward(listener)))
            .map_err(|e| EngineError::Start { message: e.to_string() })?;
        Ok(Arc::new(Self { inner: Arc::new(inner) }))
    }

    /// Mono f32 samples at the device rate. Never blocks. Rejects NaN/inf
    /// samples and rates outside 1..=384000 Hz instead of passing them on.
    pub fn push_audio(&self, samples: Vec<f32>, sample_rate: u32) -> Result<(), EngineError> {
        if sample_rate == 0 || sample_rate > MAX_SAMPLE_RATE {
            return Err(EngineError::InvalidAudio { message: format!("sample rate {sample_rate} Hz is out of range") });
        }
        if !samples.iter().all(|s| s.is_finite()) {
            return Err(EngineError::InvalidAudio { message: "samples must be finite".into() });
        }
        self.inner.push_audio(samples, sample_rate);
        Ok(())
    }

    /// Stops the pipeline (blocks up to 2 s). Safe to call twice. Called from
    /// inside `on_event` it cannot block the engine's own thread, so it stops
    /// on a helper thread and returns at once.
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    fn settings() -> EngineSettings {
        EngineSettings {
            src_lang: "en".into(),
            dst_lang: Some("de".into()),
            asr_api_key: "dg-secret-key".into(),
            asr_model: "nova-3".into(),
            llm_api_key: "sk-secret-key".into(),
            llm_base_url: "https://api.openai.com/v1".into(),
            llm_tentative_model: "gpt-4.1-nano".into(),
            llm_final_model: "gpt-4.1-mini".into(),
            llm_reasoning_effort: Some(" ".into()),
            translate_partials: false,
            glossary: String::new(),
            max_segment_ms: 8_000,
        }
    }

    fn err(s: EngineSettings) -> String {
        match s.into_config() {
            Err(e) => e.to_string(),
            Ok(_) => panic!("expected invalid settings"),
        }
    }

    #[test]
    fn valid_settings_map_and_keep_core_defaults() {
        let cfg = settings().into_config().unwrap();
        let defaults = EngineConfig::new("en", None, Secret::new(""), Secret::new(""), "", "");
        assert_eq!(cfg.dst_lang.as_deref(), Some("de"));
        assert_eq!(cfg.llm_reasoning_effort, None, "blank effort means not set");
        assert!(!cfg.translate_partials);
        assert_eq!(cfg.asr_api_key.expose(), "dg-secret-key");
        assert_eq!(cfg.max_segment, defaults.max_segment);
        assert_eq!(cfg.vad_hangover_ms, defaults.vad_hangover_ms);
        assert_eq!(cfg.max_llm_calls_per_min, defaults.max_llm_calls_per_min);
    }

    #[test]
    fn bad_settings_are_rejected_without_leaking_keys() {
        let cases: [fn(&mut EngineSettings); 6] = [
            |s| s.asr_api_key = "sk-secret key".into(),
            |s| s.llm_api_key = "sk-secret-key\n".into(),
            |s| s.src_lang = "".into(),
            |s| s.llm_final_model = "".into(),
            |s| s.llm_base_url = "http://evil.example.com/v1".into(),
            |s| s.llm_base_url = "ftp://x".into(),
        ];
        for edit in cases {
            let mut s = settings();
            edit(&mut s);
            let msg = err(s);
            assert!(msg.starts_with("invalid setting"), "{msg}");
            assert!(!msg.contains("secret"), "message leaks a key: {msg}");
        }
    }

    #[test]
    fn local_http_base_url_is_allowed() {
        for url in ["http://localhost:11434/v1", "http://127.0.0.1/v1", "http://[::1]:8000/v1", "https://openrouter.ai/api/v1"] {
            assert!(check_base_url(url).is_ok(), "{url}");
        }
        assert!(check_base_url("http://localhost.evil.com/v1").is_err());
        assert!(check_base_url("https://").is_err());
        assert!(check_base_url("http://localhost:8000@evil.example/v1").is_err());
        assert!(check_base_url("https://user:secret@example.com/v1").is_err());
        assert!(check_base_url("https://example.com/v1?token=secret").is_err());
    }

    #[test]
    fn transcription_only_needs_no_translation_settings() {
        let mut s = settings();
        s.dst_lang = None;
        s.llm_api_key.clear();
        s.llm_base_url.clear();
        s.llm_tentative_model.clear();
        s.llm_final_model.clear();
        let cfg = s.into_config().expect("transcription only accepts empty LLM fields");
        assert!(cfg.dst_lang.is_none());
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
        let event = CaptionEvent::Translation {
            segment: 7,
            committed: "Hallo".into(),
            tentative: "Welt".into(),
            status: TranslationStatus::Tentative,
            revision: 3,
        };
        doot_core::CaptionListener::on_event(&fwd, event.clone());
        assert_eq!(*rec.0.lock().unwrap(), vec![event]);
    }
}
