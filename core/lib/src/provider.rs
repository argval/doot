//! Provider contract. A provider is one streaming voice model: audio goes in,
//! caption text comes out. The engine only talks to this, so models are swappable.

use crate::event::AccountProblem;
use std::future::Future;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;
use tokio::sync::mpsc;
use tokio::time::Instant;

/// 16 kHz mono f32 audio with the time it reached the engine. A frame with no
/// samples is the end marker (pause or silence gate): the provider ends the audio
/// stream and finishes the open caption. Audio that follows resumes the stream.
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
    /// The session ended with a problem a new connection cannot fix (`Rejected` or
    /// `Account`, such as a relay close code). The engine stops. Nothing follows.
    Failed(ProviderError),
}

/// An open session: send audio in, read events out. Dropping `audio` ends the
/// session: the provider sends a `Final` for an open utterance, then closes `events`.
pub struct ProviderConnection {
    pub audio: mpsc::Sender<Timed>,
    pub events: mpsc::Receiver<ProviderEvent>,
}

#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum ProviderError {
    /// Transient (network, timeout, rate limit, server error): the engine retries with backoff.
    #[error("connection failed: {0}")]
    Connect(String),
    /// Permanent (bad key, bad model, bad settings): a retry with the same settings cannot help.
    #[error("the speech service rejected the connection: {0}")]
    Rejected(String),
    /// Relay mode: the relay refused the account. Permanent, like `Rejected`.
    #[error("{0}")]
    Account(AccountProblem),
}

pub trait SpeechProvider: Send + Sync + 'static {
    fn connect(&self) -> impl Future<Output = Result<ProviderConnection, ProviderError>> + Send;

    /// Samples of 16 kHz audio sent to the service, across connections: what it bills.
    /// The engine reads it from any thread. A provider that does not count stays at 0.
    fn sent_samples(&self) -> Arc<AtomicU64> {
        Arc::default()
    }

    /// Replaces the spelling prompt (the hint plus learned names). Each provider uses it
    /// when it can; one that cannot ignores it.
    fn set_prompt(&self, _prompt: String) {}

    /// Replaces the word list (glossary and names) for a service that takes one. A service that
    /// reads it only when it connects uses it from the next connection.
    fn set_terms(&self, _terms: Vec<String>) {}
}
