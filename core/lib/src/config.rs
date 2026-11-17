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

/// The cloud speech service. Each bills the audio sent.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Service {
    /// Gemini Live: Live Translate with a target language, Transcribe Live without.
    #[default]
    Gemini,
    /// Sarvam Saaras: English and Indian languages.
    Sarvam,
    /// OpenAI Realtime: `gpt-realtime-translate` with a target language, `gpt-live-transcribe` without.
    OpenAi,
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
    /// Names and terms the user knows are spelled right (see `clean_glossary`). They go into the
    /// speech prompt from the first connection, and into every name-learning prompt.
    pub glossary: Vec<String>,
    /// Name learning may look names up with Google Search (billed per search by Google).
    pub name_search: bool,
    /// Base URL of the Doot relay (see `relay::check_url`). With it, `api_key` and `context_key`
    /// hold the Doot session token, and every call goes through the relay. `None` = direct to the provider.
    pub relay: Option<String>,
    /// Gemini with a target language: Transcribe Live, then a text model translates each line
    /// (see `cascade`), instead of Live Translate's spoken translation. Experimental.
    pub text_translation: bool,
}

impl EngineConfig {
    /// A target equal to the source means transcription only, as in doot-legacy's router:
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
            glossary: Vec::new(),
            name_search: false,
            relay: None,
            text_translation: false,
        }
    }
}

/// Longest "What's playing?" hint kept (doot-legacy's limit).
pub const HINT_MAX_CHARS: usize = 80;

/// Collapses whitespace and keeps at most `HINT_MAX_CHARS` characters.
pub fn normalize_hint(hint: &str) -> String {
    crate::text::normalize(hint).chars().take(HINT_MAX_CHARS).collect()
}

/// Most glossary terms kept; later ones are dropped.
pub const GLOSSARY_MAX_TERMS: usize = 50;
/// Shortest and longest glossary term kept, in characters (the learner's name limits).
pub const GLOSSARY_TERM_CHARS: std::ops::RangeInclusive<usize> = 2..=48;

/// Collapses whitespace in each term, then keeps the first `GLOSSARY_MAX_TERMS` terms of 2 to 48
/// characters, without a repeat that differs only in case.
pub fn clean_glossary<S: AsRef<str>>(terms: &[S]) -> Vec<String> {
    let mut kept: Vec<String> = Vec::new();
    for term in terms.iter().map(|term| crate::text::normalize(term.as_ref())) {
        if GLOSSARY_TERM_CHARS.contains(&term.chars().count()) && !kept.iter().any(|seen| seen.to_lowercase() == term.to_lowercase()) {
            kept.push(term);
        }
        if kept.len() == GLOSSARY_MAX_TERMS {
            break;
        }
    }
    kept
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_glossary_is_trimmed_collapsed_deduplicated_and_capped() {
        let long = "x".repeat(49);
        let terms = ["  Kylian \n Mbappé ", "", "   ", "A", "MBAPPÉ", "kylian mbappé", "Yhwach", &long, "Ab"];
        assert_eq!(clean_glossary(&terms), ["Kylian Mbappé", "MBAPPÉ", "Yhwach", "Ab"]);
        let many: Vec<String> = (0..80).map(|i| format!("Term {i}")).collect();
        let kept = clean_glossary(&many);
        assert_eq!((kept.len(), kept[49].as_str()), (50, "Term 49"));
    }
}
