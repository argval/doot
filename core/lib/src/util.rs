//! Small text helpers shared by the stabilizer and the translation stage.

/// Lowercase word with edge punctuation removed, used to compare ASR
/// hypotheses. Punctuation and casing flicker between hypotheses, words do not.
pub fn norm_word(w: &str) -> String {
    let t = w.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase();
    if t.is_empty() { w.to_lowercase() } else { t }
}

pub fn split_words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

/// True when the word ends a clause (punctuation), a point where translation
/// can be committed safely.
pub fn ends_clause(w: &str) -> bool {
    w.chars()
        .last()
        .is_some_and(|c| matches!(c, '.' | ',' | ';' | ':' | '!' | '?' | '…' | '。' | '、' | '，' | '！' | '？' | '；' | '：'))
}

pub fn join(a: &str, b: &str) -> String {
    match (a.is_empty(), b.is_empty()) {
        (true, _) => b.to_owned(),
        (_, true) => a.to_owned(),
        _ => format!("{a} {b}"),
    }
}

/// Word-level Levenshtein distance.
pub fn word_distance(a: &[String], b: &[String]) -> usize {
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    for (i, wa) in a.iter().enumerate() {
        let mut cur = vec![i + 1];
        for (j, wb) in b.iter().enumerate() {
            let sub = prev[j] + usize::from(wa != wb);
            cur.push(sub.min(prev[j + 1] + 1).min(cur[j] + 1));
        }
        prev = cur;
    }
    prev[b.len()]
}

/// How many of the OLD words changed, ignoring words that were only appended.
/// 0.0 = pure growth, 1.0 = everything rewritten.
pub fn rewrite_fraction(old: &str, new: &str) -> f32 {
    let (a, b) = (split_words(old), split_words(new));
    if a.is_empty() {
        return 0.0;
    }
    let grown = b.len().saturating_sub(a.len());
    let changed = word_distance(&a, &b).saturating_sub(grown);
    changed as f32 / a.len() as f32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rewrite_fraction_ignores_growth() {
        assert_eq!(rewrite_fraction("Hallo Welt", "Hallo Welt wie geht"), 0.0);
        assert_eq!(rewrite_fraction("Hallo Welt", "Guten Tag"), 1.0);
        assert_eq!(rewrite_fraction("a b c d", "a x c d e"), 0.25);
        assert_eq!(rewrite_fraction("", "anything"), 0.0);
    }

    #[test]
    fn norm_word_strips_edges_and_case() {
        assert_eq!(norm_word("Hello,"), "hello");
        assert_eq!(norm_word("—"), "—");
        assert!(ends_clause("world,"));
        assert!(!ends_clause("world"));
    }
}
