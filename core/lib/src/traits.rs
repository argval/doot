//! Provider traits. The pipeline only talks to these, so ASR, translation and
//! VAD backends are swappable.

use std::future::Future;
use tokio::sync::mpsc;

// ---------- VAD ----------

pub trait Vad: Send {
    /// Samples per frame this VAD expects (16 kHz mono f32).
    fn frame_len(&self) -> usize;
    /// Probability (0..1) that the frame contains speech.
    fn speech_probability(&mut self, frame: &[f32]) -> f32;
}

// ---------- ASR ----------

#[derive(Debug, Clone, PartialEq)]
pub enum AsrEvent {
    /// Hypothesis for the whole current utterance so far (may still change).
    Partial(String),
    /// The utterance is finished. The provider joins its own chunks into one text.
    Final(String),
    /// The connection ended. The pipeline reconnects with backoff. The provider
    /// sends nothing for this connection after it.
    Closed(Option<String>),
}

#[derive(Debug)]
pub enum AsrCommand {
    /// 16 kHz mono f32. The provider converts to its own wire format.
    Audio(Vec<f32>),
    /// Flush the pending hypothesis. Providers without support ignore it.
    Finalize,
    KeepAlive,
}

/// An open streaming session: send commands in, read events out.
/// Dropping `commands` closes the session.
pub struct AsrConnection {
    pub commands: mpsc::Sender<AsrCommand>,
    pub events: mpsc::Receiver<AsrEvent>,
}

#[derive(Debug, thiserror::Error)]
pub enum AsrError {
    /// Transient (network, timeout, rate limit, server error): the pipeline retries with backoff.
    #[error("ASR connect failed: {0}")]
    Connect(String),
    /// Permanent (bad key, no credits, bad settings): retrying with the same config cannot help.
    #[error("ASR rejected the connection: {0}")]
    Rejected(String),
}

pub trait AsrProvider: Send + Sync + 'static {
    /// Whether `AsrCommand::Finalize` does anything. If false, the pipeline
    /// commits the stabilizer's stable text itself when speech ends.
    fn supports_finalize(&self) -> bool;
    fn connect(&self) -> impl Future<Output = Result<AsrConnection, AsrError>> + Send;
}

// ---------- Translation ----------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PassKind {
    Tentative,
    Final,
}

#[derive(Debug, Clone)]
pub struct ContextPair {
    pub source: String,
    pub translation: String,
}

#[derive(Debug, Clone)]
pub struct TranslateRequest {
    /// Text to translate: the uncommitted stable tail (tentative) or the whole sentence (final).
    pub text: String,
    pub kind: PassKind,
    pub src_lang: String,
    pub dst_lang: String,
    /// Up to 3 previous final sentences with their translations.
    pub context: Vec<ContextPair>,
    /// Tentative pass only: the part of this sentence that is already committed.
    pub committed_src: String,
    pub committed_dst: String,
    pub glossary: String,
}

#[derive(Debug, Clone, thiserror::Error)]
pub enum TranslateError {
    #[error("translation request failed: {0}")]
    Request(String),
    #[error("translation service returned {status}: {message}")]
    Http { status: u16, message: String },
    #[error("translation service returned no text")]
    Empty,
}

pub trait Translator: Send + Sync + 'static {
    fn translate(
        &self,
        request: TranslateRequest,
    ) -> impl Future<Output = Result<String, TranslateError>> + Send;
}
