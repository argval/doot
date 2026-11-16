//! The only data that crosses the FFI boundary toward the UI.

/// `Tentative` text may still change. `Final` replaces everything for the segment.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TranslationStatus {
    Tentative,
    Final,
}

/// Why the Doot relay will not caption for this account (relay mode only). Retrying the same
/// session cannot help: the host asks the user to act.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AccountProblem {
    /// The session token is missing, unknown, or revoked.
    SignInNeeded,
    /// The account has no active plan.
    NoPlan,
    /// The plan's minutes for this period are spent.
    MinutesUsedUp,
    /// Another live session started on this account.
    Replaced,
}

impl std::fmt::Display for AccountProblem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::SignInNeeded => "sign in to Doot again",
            Self::NoPlan => "the Doot account has no active plan",
            Self::MinutesUsedUp => "the Doot minutes for this period are used up",
            Self::Replaced => "captions started in another session on this account",
        })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum CaptionEvent {
    /// Latest recognition preview, split as for `Translation`: `committed` + `tentative` is the
    /// shown source text. It can change before SourceFinal, but `committed` only grows.
    SourcePartial { segment: u64, committed: String, tentative: String },
    /// The source text of a finished segment. It can be empty when the
    /// provider returned a translation without a transcript.
    SourceFinal { segment: u64, text: String },
    /// `committed` + `tentative` is the whole translation so far. Before the Final,
    /// `committed` holds the words two updates in a row agreed on and only grows. The UI
    /// draws `tentative` lighter. `revision` grows by one for every Translation event of a segment.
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
    /// What name learning knows: the program it guessed (or the hint) and how many names it
    /// holds (heard and likely). Sent when either changes.
    Context { title: String, names: u32 },
    Status { message: String },
    Error { message: String },
    /// The relay refused the account. Captions stopped and do not reconnect.
    Account { problem: AccountProblem },
}

/// Implemented by the host app. Called from a Rust thread: hop to the main
/// actor before touching UI state.
pub trait CaptionListener: Send + Sync {
    fn on_event(&self, event: CaptionEvent);
}
