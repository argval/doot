//! Translation lag for services that speak their translation (Gemini Live Translate,
//! OpenAI Realtime translate). Spoken output cannot go faster than speech, so fast
//! talk can leave it far behind its audio. The lag is measured per sentence: when the
//! n-th translated sentence finishes, it is the audio sent since the n-th source sentence finished.

use crate::provider::ProviderEvent;
use crate::text::split_sentence;
use std::collections::VecDeque;
use std::time::Duration;
use tokio::time::Instant;

/// Past this lag the session restarts without its backlog (live, 2026-11-17: Gemini fell ~30 s behind).
// ponytail: not tuned against the real services; raise it if skips come too often.
pub(crate) const MAX_TRANSLATION_LAG: Duration = Duration::from_secs(10);

/// Pairs source and translated sentences in order. A sentence the translation drops makes
/// later lags read one sentence high until `default()` starts the count again (end of a turn or line pause).
#[derive(Default)]
pub(crate) struct TranslationLag {
    /// Audio time of each finished source sentence the translation has not reached yet.
    waiting: VecDeque<Instant>,
    sources: usize,
    translations: usize,
}

impl TranslationLag {
    /// `finished` source sentences so far; only an increase counts, so revised text is safe.
    pub(crate) fn source(&mut self, finished: usize, at: Instant) {
        while self.sources < finished {
            self.sources += 1;
            self.waiting.push_back(at);
        }
    }

    /// `finished` translated sentences so far. Returns the lag when it reaches `MAX_TRANSLATION_LAG`.
    pub(crate) fn translated(&mut self, finished: usize, at: Instant) -> Option<Duration> {
        let mut lag = None;
        while self.translations < finished {
            self.translations += 1;
            if let Some(said) = self.waiting.pop_front() {
                lag = Some(at.saturating_duration_since(said));
            }
        }
        lag.filter(|lag| *lag >= MAX_TRANSLATION_LAG)
    }
}

/// Finished sentences in `text` (a sentence end with text after it).
pub(crate) fn sentences(text: &str) -> usize {
    let mut rest = text.to_owned();
    let mut count = 0;
    while let Some((_, after)) = split_sentence(&rest) {
        count += 1;
        rest = after;
    }
    count
}

/// Counts finished sentences in a stream of appended text pieces, keeping only the open tail.
#[derive(Default)]
pub(crate) struct SentenceCount {
    finished: usize,
    tail: String,
}

impl SentenceCount {
    pub(crate) fn push(&mut self, piece: &str) -> usize {
        self.tail.push_str(piece);
        while let Some((_, rest)) = split_sentence(&self.tail) {
            self.finished += 1;
            self.tail = rest;
        }
        self.finished
    }
}

/// The note shown when a session restarts to catch up.
pub(crate) fn skipped(service: &str, lag: Duration) -> ProviderEvent {
    ProviderEvent::Warning(format!("{service} translation fell {} s behind; skipped ahead to catch up", lag.as_secs()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lag_pairs_sentences_in_order_and_reports_only_past_the_limit() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut lag = TranslationLag::default();
        lag.source(2, at(1));
        lag.source(1, at(2)); // revised text with fewer sentences changes nothing
        assert_eq!(lag.translated(1, at(10)), None, "9 s is under the limit");
        assert_eq!(lag.translated(1, at(30)), None, "the same sentence counts once");
        assert_eq!(lag.translated(2, at(12)), Some(Duration::from_secs(11)));
        assert_eq!(lag.translated(3, at(40)), None, "a translation ahead of its source is not behind");
    }

    #[test]
    fn sentence_count_follows_pieces_that_split_words_and_ends() {
        let mut count = SentenceCount::default();
        assert_eq!(count.push("Hel"), 0);
        assert_eq!(count.push("lo there."), 0, "an end needs text after it");
        assert_eq!(count.push(" Next. And"), 2);
        assert_eq!(sentences("One. Two. Three"), 2);
    }
}
