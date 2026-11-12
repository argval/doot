//! Provider contract. A provider is one streaming voice model: audio goes in,
//! caption text comes out. The engine only talks to this, so models are swappable.

use std::future::Future;
use tokio::sync::mpsc;
use tokio::time::Instant;

/// 16 kHz mono f32 audio with the time it reached the engine.
pub type Timed = (Instant, Vec<f32>);

#[derive(Debug, Clone, PartialEq)]
pub enum ProviderEvent {
    /// Whole text of the open utterance so far. It can still change. An empty
    /// field means that text has not arrived (or the session only transcribes).
    Partial { source: String, translation: String },
    /// The utterance is finished. `start` and `end` bound its audio.
    Final { source: String, translation: String, start: Instant, end: Instant },
    /// Shown to the user as a status line. The session continues.
    Warning(String),
    /// The provider wants a fresh connection now (session time limit, stalled
    /// stream). Not an error. Nothing follows on this connection.
    Reconnect,
    /// The connection failed. The engine reconnects with backoff. Nothing follows.
    Closed(Option<String>),
}

/// An open session: send audio in, read events out. Dropping `audio` ends the
/// session: the provider sends a `Final` for an open utterance, then closes `events`.
pub struct ProviderConnection {
    pub audio: mpsc::Sender<Timed>,
    pub events: mpsc::Receiver<ProviderEvent>,
}

#[derive(Debug, thiserror::Error)]
pub enum ProviderError {
    /// Transient (network, timeout, rate limit, server error): the engine retries with backoff.
    #[error("connection failed: {0}")]
    Connect(String),
    /// Permanent (bad key, bad model, bad settings): a retry with the same settings cannot help.
    #[error("the speech service rejected the connection: {0}")]
    Rejected(String),
}

pub trait SpeechProvider: Send + Sync + 'static {
    fn connect(&self) -> impl Future<Output = Result<ProviderConnection, ProviderError>> + Send;
}
