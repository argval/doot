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

#[derive(Debug, Clone)]
pub struct EngineConfig {
    /// Source language code, or "auto".
    pub src_lang: String,
    /// Target language code. `None` = transcription only.
    pub dst_lang: Option<String>,
    pub api_key: Secret,
    /// Replaces the provider's default model. Preview model names change.
    pub model: Option<String>,
    /// Folder for saved sessions. `None` = do not save.
    pub history_dir: Option<PathBuf>,
}

impl EngineConfig {
    pub fn new(src_lang: impl Into<String>, dst_lang: Option<String>, api_key: Secret) -> Self {
        Self { src_lang: src_lang.into(), dst_lang, api_key, model: None, history_dir: None }
    }
}
