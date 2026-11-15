//! Engine configuration. Keys arrive from the host (CLI env vars, app Keychain)
//! and are wrapped so they can never be printed by accident.

use std::fmt;
use std::path::PathBuf;

#[derive(Clone)]
pub struct Secret(String);

impl Secret {
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Secret(***)")
    }
}

/// The cloud speech service. Both bill the audio sent.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Service {
    /// Gemini Live: Live Translate with a target language, Transcribe Live without.
    #[default]
    Gemini,
    /// Sarvam Saaras: English and Indian languages.
    Sarvam,
}

#[derive(Debug, Clone)]
pub struct EngineConfig {
    pub service: Service,
    /// Source language code, or "auto".
    pub src_lang: String,
    /// Target language code. `None` = transcription only.
    pub dst_lang: Option<String>,
    pub api_key: Secret,
    /// Replaces the provider's default model. Preview model names change.
    pub model: Option<String>,
    /// Folder for saved sessions. `None` = do not save.
    pub history_dir: Option<PathBuf>,
    /// "What's playing?": a show, film, or match name that helps spell names. Empty = none.
    pub context_hint: String,
    /// Stop sending audio after about 2 s of digital silence (see `audio::Gate`).
    pub silence_gate: bool,
    /// Gemini key for context learning (see `context`). `None` = no learning.
    pub context_key: Option<Secret>,
    /// The host runs a speaker model, so finished captions wait up to `SPEAKER_WAIT_MS` for a speaker.
    pub speaker_labels: bool,
}

impl EngineConfig {
    /// A target equal to the source means transcription only, as in doot's router:
    /// Transcribe Live, not Live Translate into the same language.
    pub fn new(src_lang: impl Into<String>, dst_lang: Option<String>, api_key: Secret) -> Self {
        let src_lang = src_lang.into();
        let dst_lang = dst_lang.filter(|dst| !dst.eq_ignore_ascii_case(&src_lang));
        Self {
            service: Service::Gemini,
            src_lang,
            dst_lang,
            api_key,
            model: None,
            history_dir: None,
            context_hint: String::new(),
            silence_gate: false,
            context_key: None,
            speaker_labels: false,
        }
    }
}

/// Longest "What's playing?" hint kept (doot's limit).
pub const HINT_MAX_CHARS: usize = 80;

/// Collapses whitespace and keeps at most `HINT_MAX_CHARS` characters.
pub fn normalize_hint(hint: &str) -> String {
    crate::text::normalize(hint).chars().take(HINT_MAX_CHARS).collect()
}
