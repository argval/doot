//! Match a finished caption to the speaker model's audio spans.
use crate::history::HistorySegment;
use crate::text::{normalize, split_sentence};
use std::collections::VecDeque;

#[derive(Clone, Copy)]
pub(crate) struct Turn {
    pub speaker: u8,
    pub start_ms: u64,
    pub end_ms: u64,
}

impl Turn {
    fn duration(&self) -> u64 {
        self.end_ms.saturating_sub(self.start_ms)
    }
}

// shortcut: reject brief detector flicker, recalibrate on annotated short replies in Phase 4.
const MIN_TURN_MS: u64 = 120;
const PAUSE_MS: u64 = 700;

/// The model groups its results by voice, and a turn can cross several model steps.
fn runs(line: &HistorySegment, turns: &VecDeque<Turn>) -> Vec<Turn> {
    let mut spans: Vec<_> = turns
        .iter()
        .filter_map(|t| {
            let start_ms = t.start_ms.max(line.start_ms);
            let end_ms = t.end_ms.min(line.end_ms);
            (end_ms > start_ms).then_some(Turn { start_ms, end_ms, ..*t })
        })
        .collect();
    spans.sort_unstable_by_key(|t| (t.speaker, t.start_ms));
    let mut merged: Vec<Turn> = Vec::new();
    for t in spans {
        if let Some(last) = merged.last_mut()
            && t.speaker == last.speaker
            && t.start_ms.saturating_sub(last.end_ms) < MIN_TURN_MS
        {
            last.end_ms = last.end_ms.max(t.end_ms);
        } else {
            merged.push(t);
        }
    }
    merged.retain(|t| t.duration() >= MIN_TURN_MS.min(line.end_ms - line.start_ms));
    merged.sort_unstable_by_key(|t| t.start_ms);
    let mut runs: Vec<Turn> = Vec::new();
    for t in merged {
        if let Some(last) = runs.last_mut()
            && t.speaker == last.speaker
            && t.start_ms.saturating_sub(last.end_ms) < PAUSE_MS
        {
            last.end_ms = t.end_ms;
        } else {
            runs.push(t);
        }
    }
    runs
}

/// Prefer complete sentences, including explicit interruptions within a sentence.
fn pieces(text: &str, runs: &[Turn], single_track: bool) -> Option<Vec<String>> {
    let count = runs.len();
    if text.is_empty() {
        return Some(vec![String::new(); count]);
    }
    let mut sentences = Vec::new();
    let mut rest = normalize(text);
    while let Some((done, tail)) = split_sentence(&rest) {
        if sentences.len() + 1 >= count {
            return None;
        }
        sentences.push(done);
        rest = tail;
    }
    sentences.push(rest);
    if sentences.len() == count {
        return Some(sentences);
    }
    let clauses: Vec<_> =
        sentences.iter().flat_map(|s| s.split_inclusive('—')).map(str::trim).filter(|p| !p.is_empty()).map(str::to_owned).collect();
    if clauses.len() == count {
        return Some(clauses);
    }
    if !single_track || clauses.len() != 1 {
        return None;
    }

    // shortcut: estimate word boundaries from voiced time until ASR provides word timestamps.
    let words: Vec<_> = text.split_whitespace().collect();
    if words.len() < count {
        return None;
    }
    let total: u64 = runs.iter().map(Turn::duration).sum();
    let mut elapsed = 0;
    let mut from = 0;
    let mut parts = Vec::new();
    for (index, turn) in runs.iter().enumerate() {
        elapsed += turn.duration();
        let boundary = (words.len() as f64 * elapsed as f64 / total as f64).round() as usize;
        let to = boundary.clamp(from + 1, words.len() - (count - index - 1));
        parts.push(words[from..to].join(" "));
        from = to;
    }
    Some(parts)
}

pub(crate) fn layout(mut line: HistorySegment, turns: &VecDeque<Turn>) -> Vec<HistorySegment> {
    let mut runs = runs(&line, turns);
    for i in 1..runs.len() {
        let overlap = runs[i - 1].end_ms.min(runs[i].end_ms).saturating_sub(runs[i].start_ms);
        // A small timing error can look like overlap. Keep it if it covers most of a short reply.
        let shorter = runs[i - 1].duration().min(runs[i].duration());
        if overlap >= MIN_TURN_MS || overlap > shorter / 2 {
            line.overlapping = true;
            return vec![line];
        }
        if overlap > 0 {
            runs[i - 1].end_ms = runs[i].start_ms + overlap / 2;
            runs[i].start_ms = runs[i - 1].end_ms;
        }
    }
    let single_track = line.source.is_empty() || line.text.is_empty();
    if runs.len() > 1
        && let Some(source) = pieces(&line.source, &runs, single_track)
        && let Some(text) = pieces(&line.text, &runs, single_track)
    {
        return runs
            .into_iter()
            .zip(source)
            .zip(text)
            .map(|((turn, source), text)| HistorySegment {
                source,
                text,
                start_ms: turn.start_ms,
                end_ms: turn.end_ms,
                speaker: Some(turn.speaker),
                overlapping: false,
            })
            .collect();
    }
    // One indivisible word can straddle a turn. Longer ambiguous exchanges stay unassigned.
    if runs.windows(2).any(|w| w[0].speaker != w[1].speaker)
        && [&line.source, &line.text].iter().any(|s| s.split_whitespace().nth(1).is_some() || split_sentence(s).is_some())
    {
        return vec![line];
    }
    let mut talked = [0u64; 9];
    for t in runs {
        talked[usize::from(t.speaker)] += t.duration();
    }
    if let Some((speaker, _)) = talked.iter().enumerate().rev().max_by_key(|(_, ms)| **ms).filter(|(_, ms)| **ms > 0) {
        line.speaker = Some(speaker as u8);
    }
    vec![line]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn split(source: &str, text: &str, spans: &[(u8, u64, u64)]) -> Vec<HistorySegment> {
        let turns = spans.iter().map(|&(speaker, start_ms, end_ms)| Turn { speaker, start_ms, end_ms }).collect();
        layout(
            HistorySegment { source: source.into(), text: text.into(), start_ms: 0, end_ms: 3000, speaker: None, overlapping: false },
            &turns,
        )
    }

    #[test]
    fn an_interruption_can_return_to_the_original_voice() {
        let parts = split("", "I was— Wait! Go on.", &[(1, 0, 1200), (1, 1500, 2900), (2, 1180, 1500)]);
        assert_eq!(
            parts.iter().map(|s| (s.text.as_str(), s.speaker)).collect::<Vec<_>>(),
            [("I was—", Some(1)), ("Wait!", Some(2)), ("Go on.", Some(1))]
        );
        assert_eq!(parts[0].end_ms, parts[1].start_ms);
    }

    #[test]
    fn brief_noise_and_model_step_boundaries_do_not_split_one_voice() {
        let parts = split("", "I can. Really.", &[(3, 0, 1000), (2, 1080, 1160), (3, 1300, 2560), (3, 2560, 3000)]);
        assert_eq!(parts.len(), 1);
        assert_eq!(parts[0].speaker, Some(3));
    }

    #[test]
    fn unpunctuated_replies_and_pauses_use_whole_words_only() {
        let parts = split("", "are you ready yes", &[(1, 0, 1800), (2, 1800, 2100)]);
        assert_eq!(parts[0].text, "are you ready");
        assert_eq!(parts[1].text, "yes");
        let parts = split("", "one two three four", &[(1, 0, 800), (1, 2200, 3000)]);
        assert_eq!(parts[1].text, "three four");
        assert_eq!(split("", "你好", &[(1, 0, 800), (1, 2200, 3000)]).len(), 1);
    }

    #[test]
    fn a_short_interjection_mostly_under_another_voice_is_overlap() {
        let parts = split("", "I think yes", &[(1, 0, 2000), (2, 1900, 2050)]);
        assert_eq!(parts.len(), 1);
        assert!(parts[0].overlapping && parts[0].speaker.is_none());
    }

    #[test]
    fn uncertain_translation_boundaries_keep_both_tracks_intact() {
        let parts = split("准备好了吗？好了。", "We are ready.", &[(1, 0, 1200), (2, 1200, 2100)]);
        assert_eq!(parts.len(), 1);
        assert_eq!(parts[0].source, "准备好了吗？好了。");
        assert_eq!(parts[0].text, "We are ready.");
        assert_eq!(parts[0].speaker, None);
    }
}
