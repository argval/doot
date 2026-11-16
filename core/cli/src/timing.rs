//! Subtitle timing score: reads two SRT or WebVTT files and measures how far the
//! caption times of the result are from the reference times.
//! Word times inside a cue are interpolated (the cue's words are spread evenly over its span),
//! so the precision is limited by the cue length: a 6 s cue cannot be scored better than about +-1 s.

use crate::words;
use std::path::Path;

/// One subtitle cue: its time span and its text (lines joined with a space).
#[derive(Debug, Clone, PartialEq)]
pub struct Cue {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
}

/// Offsets (result start minus reference start) of the matched words, in ms.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Offsets {
    pub median_abs_ms: f64,
    pub p90_abs_ms: f64,
    /// Positive = the captions come late.
    pub mean_signed_ms: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TimingScore {
    pub matched: usize,
    pub reference_words: usize,
    /// `None` when no word matched.
    pub offsets: Option<Offsets>,
}

impl TimingScore {
    /// The score as plain text lines, for the `timing` command.
    pub fn report(&self) -> String {
        let share = 100.0 * self.matched as f64 / self.reference_words.max(1) as f64;
        let mut text = format!("matched words: {} of {} reference words ({share:.1}%)", self.matched, self.reference_words);
        match self.offsets {
            Some(o) => text.push_str(&format!(
                "\nmedian absolute offset: {:.0} ms\n90th percentile absolute offset: {:.0} ms\nmean signed offset: {:+.0} ms (positive = captions come late)",
                o.median_abs_ms, o.p90_abs_ms, o.mean_signed_ms
            )),
            None => text.push_str("\nno word matched, so there are no offsets"),
        }
        text
    }
}

/// Reads and parses a subtitle file. Errors name the file.
pub fn read_cues(path: &Path) -> Result<Vec<Cue>, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    parse_cues(&text).map_err(|e| format!("{}: {e}", path.display()))
}

/// Parses SRT or WebVTT. Accepts "," or "." before milliseconds, cue numbers or none, the WEBVTT header
/// (and NOTE/STYLE/REGION blocks), multi-line text, CRLF and a BOM. Errors name the cue and the line.
pub fn parse_cues(input: &str) -> Result<Vec<Cue>, String> {
    let mut blocks: Vec<Vec<(usize, &str)>> = Vec::new();
    let mut open = false;
    for (i, line) in input.trim_start_matches('\u{feff}').lines().enumerate() {
        if line.trim().is_empty() {
            open = false;
            continue;
        }
        match blocks.last_mut() {
            Some(block) if open => block.push((i + 1, line)),
            _ => {
                blocks.push(vec![(i + 1, line)]);
                open = true;
            }
        }
    }
    let mut cues = Vec::new();
    for (index, block) in blocks.iter().enumerate() {
        let (first_line, first) = block[0];
        let n = cues.len() + 1;
        if index == 0 && first.starts_with("WEBVTT") {
            continue;
        }
        let Some(at) = block.iter().position(|(_, line)| line.contains("-->")) else {
            if ["NOTE", "STYLE", "REGION"].iter().any(|k| first.starts_with(k)) {
                continue;
            }
            return Err(format!("cue {n} (line {first_line}): no time line like \"00:00:01,000 --> 00:00:02,500\""));
        };
        if at > 1 {
            return Err(format!("cue {n} (line {first_line}): more than one line before the time line"));
        }
        let (line_no, line) = block[at];
        let (from, rest) = line.split_once("-->").unwrap_or_default();
        let to = rest.split_whitespace().next().unwrap_or_default();
        let time = |label: &str, value: &str| parse_time(value.trim()).ok_or_else(|| format!("cue {n} (line {line_no}): bad {label} time \"{}\"", value.trim()));
        let (start_ms, end_ms) = (time("start", from)?, time("end", to)?);
        if end_ms < start_ms {
            return Err(format!("cue {n} (line {line_no}): the end time is before the start time"));
        }
        let text = block[at + 1..].iter().map(|(_, l)| l.trim()).collect::<Vec<_>>().join(" ");
        cues.push(Cue { start_ms, end_ms, text });
    }
    Ok(cues)
}

/// `[HH:]MM:SS,mmm` or `[HH:]MM:SS.mmm` in ms. One to three digits after the separator.
fn parse_time(text: &str) -> Option<u64> {
    let number = |s: &str| if !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) { s.parse::<u64>().ok() } else { None };
    let (clock, fraction) = text.split_once([',', '.'])?;
    let (hours, minutes, seconds) = match clock.split(':').collect::<Vec<_>>()[..] {
        [m, s] => (0, number(m)?, number(s)?),
        [h, m, s] => (number(h)?, number(m)?, number(s)?),
        _ => return None,
    };
    if minutes > 59 || seconds > 59 || fraction.len() > 3 {
        return None;
    }
    let ms = number(fraction)? * 10u64.pow(3 - fraction.len() as u32);
    Some(((hours * 60 + minutes) * 60 + seconds) * 1000 + ms)
}

/// Every word of every cue with a start time spread evenly over the cue's span.
fn timed_words(cues: &[Cue]) -> Vec<(String, f64)> {
    let mut timed = Vec::new();
    for cue in cues {
        let list = words(&cue.text);
        let span = cue.end_ms.saturating_sub(cue.start_ms) as f64;
        let count = list.len();
        timed.extend(list.into_iter().enumerate().map(|(i, word)| (word, cue.start_ms as f64 + span * i as f64 / count as f64)));
    }
    timed
}

/// Aligns result words to reference words (word-level edit distance, only equal words count as
/// matched) and summarises result start minus reference start over the matched pairs.
// ponytail: the full distance table is O(reference x result) memory (4 bytes a cell, ~100 MB at
// 5,000 words each). Use a banded or chunked alignment for talks of an hour or more.
pub fn score(result: &[Cue], reference: &[Cue]) -> TimingScore {
    let (reference, result) = (timed_words(reference), timed_words(result));
    let (n, m) = (reference.len(), result.len());
    let width = m + 1;
    let mut table = vec![0u32; (n + 1) * width];
    for (j, cell) in table.iter_mut().take(m + 1).enumerate() {
        *cell = j as u32;
    }
    for i in 1..=n {
        table[i * width] = i as u32;
        for j in 1..=m {
            let substitute = table[(i - 1) * width + j - 1] + u32::from(reference[i - 1].0 != result[j - 1].0);
            table[i * width + j] = substitute.min(table[(i - 1) * width + j] + 1).min(table[i * width + j - 1] + 1);
        }
    }
    let mut offsets = Vec::new();
    let (mut i, mut j) = (n, m);
    while i > 0 || j > 0 {
        let here = table[i * width + j];
        if i > 0 && j > 0 && here == table[(i - 1) * width + j - 1] + u32::from(reference[i - 1].0 != result[j - 1].0) {
            if reference[i - 1].0 == result[j - 1].0 {
                offsets.push(result[j - 1].1 - reference[i - 1].1);
            }
            i -= 1;
            j -= 1;
        } else if i > 0 && here == table[(i - 1) * width + j] + 1 {
            i -= 1;
        } else {
            j -= 1;
        }
    }
    let matched = offsets.len();
    let mut absolute: Vec<f64> = offsets.iter().map(|o| o.abs()).collect();
    let summary = median(&mut absolute).map(|median_abs_ms| {
        let rank = ((0.9 * matched as f64).ceil() as usize).max(1);
        Offsets { median_abs_ms, p90_abs_ms: absolute[rank - 1], mean_signed_ms: offsets.iter().sum::<f64>() / matched as f64 }
    });
    TimingScore { matched, reference_words: n, offsets: summary }
}

/// Median of the values (the mean of the two middle ones for an even count). `None` when empty.
pub fn median(values: &mut [f64]) -> Option<f64> {
    values.sort_by(f64::total_cmp);
    let n = values.len();
    (n > 0).then(|| if n % 2 == 1 { values[n / 2] } else { (values[n / 2 - 1] + values[n / 2]) / 2.0 })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SRT: &str = "1\n00:00:01,000 --> 00:00:03,000\nthe cat sat\n\n2\n00:00:04,000 --> 00:00:06,000\non the mat\n";

    fn shifted(cues: &[Cue], ms: u64) -> Vec<Cue> {
        cues.iter().map(|c| Cue { start_ms: c.start_ms + ms, end_ms: c.end_ms + ms, text: c.text.clone() }).collect()
    }

    #[test]
    fn identical_files_match_every_word_with_zero_offset() {
        let cues = parse_cues(SRT).unwrap();
        let score = score(&cues, &cues);
        assert_eq!((score.matched, score.reference_words), (6, 6));
        let o = score.offsets.unwrap();
        assert_eq!((o.median_abs_ms, o.p90_abs_ms, o.mean_signed_ms), (0.0, 0.0, 0.0));
    }

    #[test]
    fn a_result_shifted_by_500_ms_gives_500() {
        let reference = parse_cues(SRT).unwrap();
        let o = score(&shifted(&reference, 500), &reference).offsets.unwrap();
        assert!((o.median_abs_ms - 500.0).abs() < 1e-6 && (o.mean_signed_ms - 500.0).abs() < 1e-6, "{o:?}");
        let early = score(&reference, &shifted(&reference, 500)).offsets.unwrap();
        assert!((early.mean_signed_ms + 500.0).abs() < 1e-6, "early captions are negative");
    }

    #[test]
    fn srt_and_webvtt_parse_to_the_same_cues() {
        let vtt = "WEBVTT\r\n\r\nNOTE a comment\r\n\r\n00:01.000 --> 00:03.000 align:start\r\nthe cat\r\nsat\r\n\r\n00:00:04.000 --> 00:00:06.000\r\non the mat\r\n";
        let cues = parse_cues(vtt).unwrap();
        assert_eq!(cues, vec![
            Cue { start_ms: 1000, end_ms: 3000, text: "the cat sat".into() },
            Cue { start_ms: 4000, end_ms: 6000, text: "on the mat".into() },
        ]);
        assert_eq!(parse_cues(SRT).unwrap()[0].text, "the cat sat");
        assert_eq!(parse_cues("1\n01:02:03,5 --> 01:02:04,250\nx").unwrap()[0].start_ms, 3_723_500, "short fractions are padded");
    }

    #[test]
    fn a_wrong_word_still_aligns_the_rest() {
        let reference = parse_cues(SRT).unwrap();
        let result = parse_cues(&SRT.replace("sat", "sit")).unwrap();
        let score = score(&result, &reference);
        assert_eq!((score.matched, score.reference_words), (5, 6));
        assert_eq!(score.offsets.unwrap().median_abs_ms, 0.0);
    }

    #[test]
    fn malformed_input_gives_an_error_with_the_cue_and_line() {
        let e = parse_cues("1\n00:00:01,000 --> 00:00:xx,000\nhi\n").unwrap_err();
        assert!(e.contains("cue 1") && e.contains("line 2") && e.contains("end time"), "{e}");
        let e = parse_cues("1\n00:00:01,000 --> 00:00:02,000\nok\n\n2\nno time here\n").unwrap_err();
        assert!(e.contains("cue 2") && e.contains("line 5"), "{e}");
        assert!(parse_cues("00:00:05,000 --> 00:00:01,000\nx").unwrap_err().contains("before"));
        assert!(parse_cues("00:61:00,000 --> 00:62:00,000\nx").is_err(), "minutes over 59");
    }
}
