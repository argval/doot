//! Engine configuration. Keys arrive from the host (CLI env vars, app Keychain)
//! and are wrapped so they can never be printed by accident.

use std::fmt;
use std::time::Duration;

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
    /// Source language code, or "auto" (only works if the ASR provider supports it).
    pub src_lang: String,
    /// Target language code. `None` = transcription only.
    pub dst_lang: Option<String>,

    pub asr_api_key: Secret,
    pub asr_model: String,
    /// Silence the ASR waits for before ending an utterance.
    pub asr_endpointing_ms: u32,

    pub llm_api_key: Secret,
    pub llm_base_url: String,
    pub llm_tentative_model: String,
    pub llm_final_model: String,
    /// Sent as `reasoning_effort` when set (e.g. "none", "low"). Reasoning
    /// models are slow without it. `None` = field omitted.
    pub llm_reasoning_effort: Option<String>,
    pub llm_timeout: Duration,
    pub glossary: String,

    /// Force a final when one segment runs this long.
    pub max_segment: Duration,
    /// How long to wait for the ASR to answer `finalize()` before committing locally.
    pub finalize_timeout: Duration,

    pub translate_partials: bool,
    pub trigger_words: usize,
    pub trigger_ms: u64,
    /// A pause this long commits the translation. Must be shorter than `vad_hangover_ms`.
    pub commit_pause_ms: u64,
    /// Hold a tentative update that rewrites more than this fraction of old words.
    pub damping_fraction: f32,
    /// Spend cap: tentative translation pauses above this many LLM calls per minute.
    pub max_llm_calls_per_min: usize,

    pub vad_threshold: f32,
    pub vad_pre_roll_ms: u32,
    pub vad_hangover_ms: u32,
}

impl EngineConfig {
    /// Required values as arguments, tunables at their documented defaults.
    /// The defaults for the translation tunables are guesses; tune from metrics.
    pub fn new(
        src_lang: impl Into<String>,
        dst_lang: Option<String>,
        asr_api_key: Secret,
        llm_api_key: Secret,
        llm_tentative_model: impl Into<String>,
        llm_final_model: impl Into<String>,
    ) -> Self {
        Self {
            src_lang: src_lang.into(),
            dst_lang,
            asr_api_key,
            asr_model: "nova-3".into(),
            asr_endpointing_ms: 300,
            llm_api_key,
            llm_base_url: "https://api.openai.com/v1".into(),
            llm_tentative_model: llm_tentative_model.into(),
            llm_final_model: llm_final_model.into(),
            llm_reasoning_effort: None,
            llm_timeout: Duration::from_secs(15),
            glossary: String::new(),
            max_segment: Duration::from_secs(8),
            finalize_timeout: Duration::from_millis(1500),
            translate_partials: true,
            trigger_words: 4,
            trigger_ms: 400,
            commit_pause_ms: 350,
            damping_fraction: 0.5,
            max_llm_calls_per_min: 240,
            vad_threshold: 0.5,
            vad_pre_roll_ms: 300,
            vad_hangover_ms: 700,
        }
    }
}
