//! Segment state machine + LocalAgreement-2 stabilizer. Pure logic: no I/O, no
//! clocks of its own, so it is tested with hand-written hypothesis lists.
//!
//! A source word becomes "stable" only after two consecutive ASR hypotheses
//! agree on it. Stable words never retract. Finals override everything.
//! The core assigns segment IDs here, on the first partial of a new utterance.
//!
//! Known limit: words are whitespace-separated, so languages without spaces
//! (Chinese, Japanese) only stabilize when the whole hypothesis repeats.

use crate::util::{norm_word, split_words, word_distance};
use std::time::Duration;
use tokio::time::Instant;

#[derive(Debug, Clone, PartialEq)]
pub enum SegEvent {
    /// A new segment opened on its first partial.
    Opened { id: u64 },
    /// The stable (agreed) prefix grew. `words` is the whole stable prefix.
    Stable { id: u64, words: Vec<String> },
    /// The segment ended. `forced` = time limit or VAD/commit, not an ASR final.
    Final { id: u64, text: String, forced: bool },
    /// The segment ended with nothing to show (the UI never saw it). Free its state.
    Dropped { id: u64 },
}

struct Current {
    id: u64,
    opened_at: Instant,
    prev_hyp: Vec<String>, // normalized words of the previous hypothesis
    stable: Vec<String>,   // display words that are stable
}

pub struct Segmenter {
    next_id: u64,
    max_segment: Duration,
    current: Option<Current>,
    /// Normalized words already committed by forced ends in the current ASR
    /// utterance. Every later hypothesis still contains them, so they are stripped.
    consumed: Vec<String>,
}

impl Segmenter {
    pub fn new(max_segment: Duration) -> Self {
        Self { next_id: 1, max_segment, current: None, consumed: Vec::new() }
    }

    pub fn current_id(&self) -> Option<u64> {
        self.current.as_ref().map(|c| c.id)
    }

    /// Display words and normalized words of `text` without the consumed prefix.
    fn strip(&self, text: &str) -> (Vec<String>, Vec<String>) {
        let words = split_words(text);
        let norm: Vec<String> = words.iter().map(|w| norm_word(w)).collect();
        let skip = if self.consumed.is_empty() || norm.starts_with(&self.consumed) {
            self.consumed.len().min(words.len())
        } else {
            self.best_prefix_len(&norm)
        };
        (words[skip..].to_vec(), norm[skip..].to_vec())
    }

    /// The ASR revised or inserted a word inside the committed region. Pick the
    /// hypothesis prefix (within +-4 words) that is closest to what we committed.
    /// A shared leading run does not change the edit distance, so it is skipped:
    /// cost depends on how far back the ASR revised, not on the utterance length
    /// (one ASR utterance can run for minutes of nonstop speech).
    fn best_prefix_len(&self, hyp: &[String]) -> usize {
        let m = self.consumed.len();
        let (lo, hi) = (m.saturating_sub(4), (m + 4).min(hyp.len()));
        let same = self.consumed.iter().zip(hyp).take_while(|(a, b)| a == b).count().min(lo);
        (lo..=hi)
            .min_by_key(|&k| (word_distance(&self.consumed[same..], &hyp[same..k]), k.abs_diff(m)))
            .unwrap_or(hyp.len())
    }

    fn open(&mut self, now: Instant) -> u64 {
        let id = self.next_id;
        self.next_id += 1;
        self.current = Some(Current { id, opened_at: now, prev_hyp: Vec::new(), stable: Vec::new() });
        id
    }

    pub fn on_partial(&mut self, text: &str, now: Instant) -> Vec<SegEvent> {
        let (disp, norm) = self.strip(text);
        if norm.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        if self.current.is_none() {
            out.push(SegEvent::Opened { id: self.open(now) });
        }
        let Some(cur) = self.current.as_mut() else { return out };
        let agree = cur.prev_hyp.iter().zip(&norm).take_while(|(a, b)| a == b).count();
        if agree > cur.stable.len() {
            cur.stable = disp[..agree].to_vec();
            out.push(SegEvent::Stable { id: cur.id, words: cur.stable.clone() });
        }
        cur.prev_hyp = norm;
        out.extend(self.on_tick(now));
        out
    }

    /// The ASR ended the utterance. The final text overrides all partials.
    pub fn on_final(&mut self, text: &str, now: Instant) -> Vec<SegEvent> {
        let (disp, norm) = self.strip(text);
        self.consumed.clear();
        if norm.is_empty() {
            // Everything was already committed by forced ends.
            return self.current.take().map(|c| SegEvent::Dropped { id: c.id }).into_iter().collect();
        }
        let mut out = Vec::new();
        let id = match self.current.take() {
            Some(c) => c.id,
            None => {
                let id = self.open(now);
                out.push(SegEvent::Opened { id });
                self.current = None;
                id
            }
        };
        out.push(SegEvent::Final { id, text: disp.join(" "), forced: false });
        out
    }

    /// Forced end when a segment runs past `max_segment`. Call on a timer too,
    /// because the ASR may stop sending partials.
    pub fn on_tick(&mut self, now: Instant) -> Vec<SegEvent> {
        let due = self
            .current
            .as_ref()
            .is_some_and(|c| !c.stable.is_empty() && now.duration_since(c.opened_at) >= self.max_segment);
        if due { self.commit_stable() } else { Vec::new() }
    }

    /// End the open segment with its stable text (VAD closed with no ASR final,
    /// finalize timed out, or the connection dropped). A segment with no stable
    /// words is dropped silently: the UI never saw it.
    pub fn commit_stable(&mut self) -> Vec<SegEvent> {
        let Some(cur) = self.current.take() else { return Vec::new() };
        if cur.stable.is_empty() {
            return vec![SegEvent::Dropped { id: cur.id }];
        }
        self.consumed.extend(cur.stable.iter().map(|w| norm_word(w)));
        vec![SegEvent::Final { id: cur.id, text: cur.stable.join(" "), forced: true }]
    }

    /// The ASR connection was lost: its next hypothesis starts from scratch.
    pub fn on_connection_lost(&mut self) -> Vec<SegEvent> {
        let out = self.commit_stable();
        self.consumed.clear();
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seg() -> Segmenter {
        Segmenter::new(Duration::from_secs(8))
    }

    fn stable_text(ev: &[SegEvent]) -> Option<String> {
        ev.iter().find_map(|e| match e {
            SegEvent::Stable { words, .. } => Some(words.join(" ")),
            _ => None,
        })
    }

    #[tokio::test(start_paused = true)]
    async fn word_needs_two_agreeing_hypotheses() {
        let mut s = seg();
        let t = Instant::now();
        let e1 = s.on_partial("hello wor", t);
        assert_eq!(e1, vec![SegEvent::Opened { id: 1 }], "first hypothesis opens the segment, shows nothing");
        let e2 = s.on_partial("hello world how", t);
        assert_eq!(stable_text(&e2).as_deref(), Some("hello"), "only the agreed word shows");
        let e3 = s.on_partial("hello world how are", t);
        assert_eq!(stable_text(&e3).as_deref(), Some("hello world how"));
    }

    #[tokio::test(start_paused = true)]
    async fn punctuation_and_case_changes_do_not_break_agreement() {
        let mut s = seg();
        let t = Instant::now();
        s.on_partial("hello world", t);
        let e = s.on_partial("Hello, world how", t);
        assert_eq!(stable_text(&e).as_deref(), Some("Hello, world"), "shows the latest spelling");
    }

    #[tokio::test(start_paused = true)]
    async fn stable_words_never_retract() {
        let mut s = seg();
        let t = Instant::now();
        s.on_partial("one two three", t);
        s.on_partial("one two three four", t);
        let e = s.on_partial("one too three four five", t); // ASR flips a stable word
        assert!(stable_text(&e).is_none(), "no retraction event: {e:?}");
    }

    #[tokio::test(start_paused = true)]
    async fn final_overrides_partials_and_closes_segment() {
        let mut s = seg();
        let t = Instant::now();
        s.on_partial("hello world", t);
        let e = s.on_final("Hello world, how are you?", t);
        assert_eq!(e, vec![SegEvent::Final { id: 1, text: "Hello world, how are you?".into(), forced: false }]);
        let next = s.on_partial("next one", t);
        assert_eq!(next, vec![SegEvent::Opened { id: 2 }], "next utterance gets a new id");
    }

    #[tokio::test(start_paused = true)]
    async fn final_without_partials_still_gets_an_id() {
        let mut s = seg();
        let e = s.on_final("short", Instant::now());
        assert_eq!(e.len(), 2);
        assert_eq!(e[1], SegEvent::Final { id: 1, text: "short".into(), forced: false });
    }

    #[tokio::test(start_paused = true)]
    async fn forced_end_commits_stable_prefix_and_strips_it_from_later_hypotheses() {
        let mut s = Segmenter::new(Duration::from_secs(8));
        let t0 = Instant::now();
        s.on_partial("a b c", t0);
        s.on_partial("a b c d e", t0); // stable: a b c
        tokio::time::advance(Duration::from_secs(9)).await;
        let forced = s.on_partial("a b c d e f", Instant::now());
        assert!(forced.contains(&SegEvent::Final { id: 1, text: "a b c d e".into(), forced: true }), "{forced:?}");
        // The ASR still sends the whole utterance. The committed words are stripped.
        let e1 = s.on_partial("a b c d e f g", Instant::now());
        assert_eq!(e1, vec![SegEvent::Opened { id: 2 }]);
        let e2 = s.on_partial("a b c d e f g h", Instant::now());
        assert_eq!(stable_text(&e2).as_deref(), Some("f g"), "new segment holds only new words");
        // The ASR final of the whole utterance only yields the remainder.
        let fin = s.on_final("a b c d e f g h i", Instant::now());
        assert_eq!(fin, vec![SegEvent::Final { id: 2, text: "f g h i".into(), forced: false }]);
    }

    #[tokio::test(start_paused = true)]
    async fn strip_survives_a_word_the_asr_added_inside_the_committed_part() {
        // Seen with the real ASR: an interim hypothesis agreed on "learn to speech",
        // later hypotheses said "learn to understand speech".
        let mut s = Segmenter::new(Duration::from_secs(8));
        let t0 = Instant::now();
        s.on_partial("we learn to speech it is", t0);
        s.on_partial("we learn to speech it is hard", t0);
        tokio::time::advance(Duration::from_secs(9)).await;
        let e = s.on_tick(Instant::now());
        assert_eq!(e, vec![SegEvent::Final { id: 1, text: "we learn to speech it is".into(), forced: true }]);
        let e = s.on_final("we learn to understand speech it is hard problem", Instant::now());
        assert_eq!(e.last(), Some(&SegEvent::Final { id: 2, text: "hard problem".into(), forced: false }), "{e:?}");
    }

    #[tokio::test(start_paused = true)]
    async fn final_after_everything_was_committed_emits_nothing() {
        let mut s = seg();
        let t = Instant::now();
        s.on_partial("x y", t);
        s.on_partial("x y z", t); // stable: x y
        let committed = s.commit_stable();
        assert_eq!(committed, vec![SegEvent::Final { id: 1, text: "x y".into(), forced: true }]);
        assert!(s.on_final("x y", t).is_empty(), "no duplicate final");
        // consumed was reset, so the next utterance starts clean
        assert_eq!(s.on_partial("x y", t), vec![SegEvent::Opened { id: 2 }]);
    }

    #[tokio::test(start_paused = true)]
    async fn segment_without_stable_words_is_dropped_silently() {
        let mut s = seg();
        s.on_partial("only once", Instant::now());
        assert_eq!(s.commit_stable(), vec![SegEvent::Dropped { id: 1 }]);
    }

    #[tokio::test(start_paused = true)]
    async fn lost_connection_commits_and_resets() {
        let mut s = seg();
        let t = Instant::now();
        s.on_partial("p q", t);
        s.on_partial("p q r", t);
        let e = s.on_connection_lost();
        assert_eq!(e, vec![SegEvent::Final { id: 1, text: "p q".into(), forced: true }]);
        // A fresh session repeats nothing from before: no stripping.
        let e = s.on_partial("new words", t);
        assert_eq!(e, vec![SegEvent::Opened { id: 2 }]);
    }
}
