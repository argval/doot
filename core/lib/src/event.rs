//! The only data that crosses the FFI boundary toward the UI.

/// `Tentative` text may still change. `Final` replaces everything for the segment.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TranslationStatus {
    Tentative,
    Final,
}

#[derive(Debug, Clone, PartialEq)]
pub enum CaptionEvent {
    /// Latest recognition preview. It can change before SourceFinal.
    SourcePartial { segment: u64, text: String },
    /// The source text of a finished segment. It can be empty when the
    /// provider returned a translation without a transcript.
    SourceFinal { segment: u64, text: String },
    /// `committed` + `tentative` is the whole translation so far. The UI
    /// replaces the line and draws `tentative` lighter. `revision` grows by one
    /// for every Translation event of a segment.
    Translation {
        segment: u64,
        committed: String,
        tentative: String,
        status: TranslationStatus,
        revision: u32,
    },
    /// Who spoke a finished segment: 1 is the first voice heard in the session, 2 the next.
    /// Sent after the segment's final events, and only when the host's speaker model knows.
    Speaker { segment: u64, speaker: u8 },
    Status { message: String },
    Error { message: String },
}

/// Implemented by the host app. Called from a Rust thread: hop to the main
/// actor before touching UI state.
pub trait CaptionListener: Send + Sync {
    fn on_event(&self, event: CaptionEvent);
}
