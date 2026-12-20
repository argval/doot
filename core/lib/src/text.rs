//! Caption text helpers, ported from doot-legacy's gateway (`merge-text.ts`,
//! `session/sentences.ts`, `speech/gemini/languages.ts`): join streamed pieces,
//! split a finished sentence off a long caption, and drop source-language leaks.

/// Collapses every run of whitespace to one space and trims the ends.
pub fn normalize(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

// ---------- merging streamed pieces ----------

/// Joins a streamed piece onto the caption so far and returns the new caption.
/// `incremental`: the stream sends new pieces, not cumulative snapshots, so only
/// a tail overlap counts as a repeat. `collapse_first = false` keeps an emphatic
/// repeat ("Get back Get back") in the first piece of a caption.
pub fn merge_streaming(existing: &str, incoming: &str, collapse_first: bool, incremental: bool) -> String {
    let collapse = |text: &str| if !collapse_first && existing.is_empty() { normalize(text) } else { collapse_stutter(text) };
    let snapshot = !incremental;
    let incoming = normalize(incoming);
    if existing.is_empty() {
        return collapse(&incoming);
    }
    if incoming.is_empty() {
        return existing.to_owned();
    }
    if incoming == existing || (snapshot && existing.starts_with(&incoming)) {
        return collapse(existing);
    }
    if incoming.starts_with(existing) {
        return collapse(&incoming);
    }
    let (old, new) = (tokenize(existing), tokenize(&incoming));
    if snapshot && contains_phrase(&old, &new) {
        return collapse(existing);
    }
    if contains_phrase(&new, &old) || has_prefix(&new, &old) {
        return collapse(&incoming);
    }
    if snapshot && has_prefix(&old, &new) {
        return collapse(existing);
    }
    // A provider can replace a snapshot after it corrects a word. A long shared
    // prefix marks that as a revision, not new speech.
    if snapshot && shares_long_prefix(&old, &new) {
        return collapse(&incoming);
    }
    for size in (1..=new.len().min(old.len())).rev() {
        if same_words(&old[old.len() - size..], &new[..size]) {
            if size == new.len() {
                return collapse(existing);
            }
            let joined: Vec<&str> = old.iter().chain(&new[size..]).copied().collect();
            return collapse(&join_tokens(existing, &joined));
        }
    }
    collapse(&format!("{existing} {incoming}"))
}

/// Removes stutters: a word repeated three or more times keeps two copies, and
/// a repeated trailing phrase of two to eight words keeps one copy.
pub fn collapse_stutter(text: &str) -> String {
    let text = normalize(text);
    let mut words: Vec<&str> = Vec::new();
    for word in tokenize(&text) {
        let n = words.len();
        if n >= 2 && same_word(words[n - 1], word) && same_word(words[n - 2], word) {
            continue;
        }
        words.push(word);
    }
    let mut end = words.len();
    let longest = |end: usize| 8.min(end / 2);
    let mut n = longest(end);
    // ponytail: doot-legacy allows one-token repeats in unspaced text because ICU gives
    // whole words. Tokens here are single characters there, so two is the minimum.
    while n >= 2 {
        if same_words(&words[end - n..end], &words[end - 2 * n..end - n]) {
            end -= n;
            n = longest(end); // a cut can expose a longer trailing repeat
        } else {
            n -= 1;
        }
    }
    join_tokens(&text, &words[..end])
}

/// Words of normalized text. Text without spaces gets one token per character
/// of a script that is written without spaces, and one token per other run.
/// ponytail: doot-legacy uses the ICU word segmenter; add `icu_segmenter` if
/// per-character tokens merge Chinese, Japanese, or Thai captions badly.
fn tokenize(text: &str) -> Vec<&str> {
    if text.contains(' ') {
        return text.split(' ').filter(|w| !w.is_empty()).collect();
    }
    let mut tokens = Vec::new();
    let mut run = None;
    for (i, c) in text.char_indices() {
        if spaceless(c) {
            if let Some(start) = run.take() {
                tokens.push(&text[start..i]);
            }
            tokens.push(&text[i..i + c.len_utf8()]);
        } else if run.is_none() {
            run = Some(i);
        }
    }
    if let Some(start) = run {
        tokens.push(&text[start..]);
    }
    tokens
}

/// Thai, Lao, Myanmar, Khmer, kana, Han, and their punctuation.
fn spaceless(c: char) -> bool {
    matches!(c as u32, 0x0E00..=0x0EFF | 0x1000..=0x109F | 0x1780..=0x17FF | 0x3000..=0x30FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0xFF00..=0xFFEF)
}

fn join_tokens(sample: &str, tokens: &[&str]) -> String {
    tokens.join(if sample.contains(' ') { " " } else { "" })
}

fn is_punctuation(c: char) -> bool {
    c.is_ascii_punctuation()
        || c.is_whitespace()
        || matches!(c as u32, 0xA1 | 0xAB | 0xBB | 0xBF | 0x0964 | 0x0965 | 0x2010..=0x205E | 0x3001..=0x3003 | 0x3008..=0x3011 | 0xFF01..=0xFF0F | 0xFF1A..=0xFF1F)
}

/// Same word when case and edge punctuation are ignored. Punctuation alone never matches.
fn same_word(a: &str, b: &str) -> bool {
    let key = |w: &str| w.trim_matches(is_punctuation).to_lowercase();
    let a = key(a);
    !a.is_empty() && a == key(b)
}

fn same_words(a: &[&str], b: &[&str]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| same_word(x, y))
}

fn contains_phrase(hay: &[&str], needle: &[&str]) -> bool {
    !needle.is_empty() && hay.windows(needle.len()).any(|w| same_words(w, needle))
}

fn has_prefix(words: &[&str], prefix: &[&str]) -> bool {
    prefix.len() <= words.len() && same_words(&words[..prefix.len()], prefix)
}

fn shares_long_prefix(a: &[&str], b: &[&str]) -> bool {
    let shared = a.iter().zip(b).take_while(|(x, y)| same_word(x, y)).count();
    shared > 0 && shared * 2 >= a.len().min(b.len())
}

// ---------- sentences ----------

/// Splits the first finished sentence off `text`. Returns `None` when no
/// sentence has ended or nothing follows it.
/// ponytail: doot-legacy uses the ICU sentence segmenter. This covers Latin, CJK, and
/// Devanagari sentence ends; extend the rules from real failures.
pub fn split_sentence(text: &str) -> Option<(String, String)> {
    let text = normalize(text);
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i].1;
        let wide = matches!(c, '。' | '！' | '？');
        if !wide && !matches!(c, '.' | '!' | '?' | '…' | '।' | '॥') {
            i += 1;
            continue;
        }
        let mut after = i + 1;
        while chars.get(after).is_some_and(|x| matches!(x.1, '"' | '\'' | '”' | '’' | ')' | ']' | '»')) {
            after += 1;
        }
        let ends = match chars.get(after).map(|x| x.1) {
            None => false,
            Some(_) if wide => true,
            // "approx. the" continues the sentence: no break before a lowercase letter.
            Some(' ') => c != '.' || !chars.get(after + 1).is_some_and(|x| x.1.is_lowercase()),
            Some(_) => false,
        };
        if ends {
            let cut = chars[after].0;
            let (done, rest) = (text[..cut].trim(), text[cut..].trim());
            if !rest.is_empty() && !ends_with_abbreviation(done) {
                return Some((done.to_owned(), rest.to_owned()));
            }
        }
        i = after;
    }
    None
}

/// Titles and initials ("Dr.", "J.") do not end a sentence.
fn ends_with_abbreviation(sentence: &str) -> bool {
    let Some(body) = sentence.strip_suffix('.') else { return false };
    let word = body.rsplit(|c: char| !c.is_alphanumeric()).next().unwrap_or("");
    matches!(word, "Mr" | "Mrs" | "Ms" | "Dr" | "Prof" | "Sr" | "Jr") || (word.len() == 1 && word.as_bytes()[0].is_ascii_uppercase())
}

/// True when `text` ends with sentence-ending punctuation and not an abbreviation or ellipsis.
pub fn ends_sentence(text: &str) -> bool {
    let trimmed = text.trim().trim_end_matches(['"', '\'', '”', '’', ')', ']', '»']);
    let Some(last) = trimmed.chars().last() else { return false };
    if !trimmed.chars().any(char::is_alphanumeric) {
        return false;
    }
    match last {
        '。' | '！' | '？' | '!' | '?' | '।' | '॥' => true,
        '.' => !trimmed.ends_with("..") && !ends_with_abbreviation(trimmed),
        _ => false,
    }
}

/// Splits `text` at the last finished sentence boundary into `(finished, tail)`.
/// A sentence at the end of `text` counts as finished when `ends_sentence` is true.
pub fn split_finished_prefix(text: &str) -> (String, String) {
    let text = normalize(text);
    if text.is_empty() {
        return (String::new(), String::new());
    }
    let mut finished = String::new();
    let mut rest = text;
    while let Some((done, after)) = split_sentence(&rest) {
        finished = append_committed(&finished, &done);
        rest = after;
    }
    if ends_sentence(&rest) {
        finished = append_committed(&finished, &rest);
        rest.clear();
    }
    (finished, rest)
}

/// Joins a carried-over fragment with the next activity's text.
pub fn join_continuation(carry: &str, next: &str) -> String {
    join_continuation_with_offset(carry, next).0
}

/// Joins a carried-over fragment with the next activity's text, returning the normalized
/// combined text and the byte offset where `next` starts inside it.
pub fn join_continuation_with_offset(carry: &str, next: &str) -> (String, usize) {
    let (carry, next) = (normalize(carry), normalize(next));
    if carry.is_empty() {
        return (next, 0);
    }
    if next.is_empty() {
        let end = carry.len();
        return (carry, end);
    }
    let attach = next.chars().next().is_some_and(|c| {
        matches!(c, '.' | ',' | '!' | '?' | ';' | ':' | '…' | '।' | '॥' | '。' | '！' | '？' | '、' | '，' | ')' | ']' | '”' | '’' | '»')
            || (spaceless(c) && carry.chars().last().is_some_and(spaceless))
    });
    if attach {
        let offset = carry.len();
        (format!("{carry}{next}"), offset)
    } else {
        let offset = carry.len() + 1;
        (format!("{carry} {next}"), offset)
    }
}

/// Removes text that an earlier split already finished, for a provider that
/// sends the whole utterance again. Only letters and digits are compared: the
/// service sends the same text again with a space dropped ("andwelcome") or
/// with new punctuation. The cut must fall at a word boundary ("He" stays in "Help").
pub fn text_after_committed(incoming: &str, committed: &str) -> String {
    let (incoming, committed) = (normalize(incoming), normalize(committed));
    if committed.is_empty() || incoming.is_empty() {
        return incoming;
    }
    match letters_end(&incoming, &committed) {
        Some(end) => incoming[end..].trim().to_owned(),
        None => incoming,
    }
}

/// Removes earlier captions from a cumulative transcript, including small word corrections.
/// Incremental translation pieces must use `text_after_committed` to keep real repeated speech.
pub fn snapshot_after_committed(incoming: &str, committed: &str) -> String {
    let (incoming, committed) = (normalize(incoming), normalize(committed));
    if committed.is_empty() || incoming.is_empty() {
        return incoming;
    }
    match letters_end(&incoming, &committed).or_else(|| aligned_end(&incoming, &committed)) {
        Some(end) => incoming[end..].trim().to_owned(),
        None => incoming,
    }
}

/// Where `committed` ends in `incoming` when their letters and digits match exactly.
fn letters_end(incoming: &str, committed: &str) -> Option<usize> {
    let mut letters = incoming.char_indices().filter(|(_, c)| c.is_alphanumeric());
    let mut end = 0;
    for expected in committed.chars().filter(|c| c.is_alphanumeric()) {
        match letters.next() {
            Some((i, c)) if c.to_lowercase().eq(expected.to_lowercase()) => end = i + c.len_utf8(),
            _ => return None,
        }
    }
    // Punctuation right after the finished text belongs to it.
    end += incoming[end..].find(|c: char| c.is_alphanumeric() || c == ' ').unwrap_or(incoming.len() - end);
    let (done, rest) = incoming.split_at(end);
    (rest.is_empty() || rest.starts_with(' ') || done.ends_with(|c: char| !c.is_alphanumeric())).then_some(end)
}

/// Finds the prefix with the fewest word changes, preferring the original length on a tie.
/// Rejects a match when more than a third of the committed words differ.
fn aligned_end(incoming: &str, committed: &str) -> Option<usize> {
    let fold = |word: &str| word.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect::<String>();
    let words = |text| tokenize(text).into_iter().map(|word| (fold(word), word)).filter(|(folded, _)| !folded.is_empty()).collect::<Vec<_>>();
    let (done, next) = (words(committed), words(incoming));
    // row[j]: changes between the committed words so far and the first j incoming words.
    let mut row: Vec<usize> = (0..=next.len()).collect();
    for (i, (word, _)) in done.iter().enumerate() {
        let mut diagonal = row[0];
        row[0] = i + 1;
        for j in 1..=next.len() {
            let replaced = diagonal + usize::from(*word != next[j - 1].0);
            diagonal = row[j];
            row[j] = replaced.min(row[j] + 1).min(row[j - 1] + 1);
        }
    }
    let (j, &changes) = row.iter().enumerate().min_by_key(|(j, changes)| (**changes, j.abs_diff(done.len()), *j))?;
    (j > 0 && changes * 3 <= done.len()).then(|| word_end(incoming, next[j - 1].1))
}

/// Splits a new hypothesis of a live caption into a stable prefix and a tentative tail
/// ("LocalAgreement"): words that `previous` and `next` share at the start become stable.
/// `stable` never shrinks. When `next` revises it, the tail is what `next` adds after it.
pub fn stable_split(previous: &str, stable: &str, next: &str) -> (String, String) {
    if !next.starts_with(stable) {
        return (stable.to_owned(), tail_after(stable, next));
    }
    let words = tokenize(next);
    let agreed = tokenize(previous).iter().zip(&words).take_while(|(a, b)| a == b).count();
    let cut = agreed.checked_sub(1).map_or(0, |last| word_end(next, words[last])).max(stable.len());
    (next[..cut].to_owned(), next[cut..].to_owned())
}

/// What `next` adds after the words of `stable`, which it revised. A letter match (a dropped
/// space, new punctuation) finds the cut; else as many words as `stable` has are skipped.
fn tail_after(stable: &str, next: &str) -> String {
    let mut rest = text_after_committed(next, stable);
    if rest == normalize(next) {
        let words = tokenize(next);
        rest = words.get(tokenize(stable).len()..).map_or_else(String::new, |tail| join_tokens(next, tail));
    }
    if rest.is_empty() || !next.contains(' ') { rest } else { format!(" {rest}") }
}

/// Byte offset in `text` just after `word`, a slice of `text` from `tokenize`.
fn word_end(text: &str, word: &str) -> usize {
    word.as_ptr() as usize - text.as_ptr() as usize + word.len()
}

pub fn append_committed(base: &str, next: &str) -> String {
    let (left, right) = (normalize(base), normalize(next));
    if left.is_empty() || right.starts_with(&left) {
        right
    } else if right.is_empty() || left.starts_with(&right) {
        left
    } else {
        format!("{left} {right}")
    }
}

// ---------- source-language leaks ----------

const EN: &[&str] = &[
    "the", "and", "that", "with", "from", "this", "have", "will", "would", "they", "their", "when", "than", "today", "country", "little", "tougher",
    "invoke", "enemies", "ran", "run", "know",
];
const ES: &[&str] = &[
    "el", "la", "los", "las", "un", "una", "del", "que", "por", "para", "como", "pero", "aunque", "también", "despues", "después", "permite", "años",
    "anos", "vigente", "aun", "aún", "migrantes", "catorce", "arrestar", "deportar", "esta", "este", "ley", "sigue", "hoy", "mayores", "siglos",
    "cargos", "acargos",
];
const FR: &[&str] = &[
    "le", "les", "une", "des", "dans", "pour", "avec", "est", "sont", "pas", "plus", "comme", "cette", "cet", "ces", "encore", "après", "apres",
    "vigueur", "siècles", "siecles", "loi", "permet", "arrêter", "arreter", "deux", "migrants",
];
const DE: &[&str] = &[
    "der", "die", "das", "und", "ist", "nicht", "mit", "von", "für", "den", "dem", "ein", "eine", "auch", "dieses", "diese", "dieser", "gesetz",
    "noch", "kraft", "erlaubt", "migranten", "verhaften", "heute", "jahrhunderte",
];

/// How many signs of `language` the text has, or `None` for a language without a marker list.
fn language_score(text: &str, language: &str) -> Option<usize> {
    let words = match language {
        "en" => EN,
        "es" => ES,
        "fr" => FR,
        "de" => DE,
        "hi" => return Some(text.chars().filter(|c| ('\u{0900}'..='\u{097F}').contains(c)).count()),
        _ => return None,
    };
    Some(text.split(|c: char| !c.is_alphabetic()).filter(|w| words.contains(&w.to_lowercase().as_str())).count())
}

/// Gemini Live Translate sometimes puts source-language speech into the
/// translated stream. Drops each sentence that shows source-language markers
/// and no more target-language markers.
/// Differs from doot-legacy: a sentence with no source markers is always kept, so a
/// short translation such as "Gracias." is not lost.
pub fn drop_source_leaks(text: &str, target: &str, source: &str) -> String {
    let text = normalize(text);
    let primary = |code: &str| code.split(['-', '_']).next().unwrap_or("").to_lowercase();
    let (target, source) = (primary(target), primary(source));
    if source == target || language_score("", &source).is_none() || language_score("", &target).is_none() {
        return text;
    }
    let mut kept: Vec<&str> = Vec::new();
    let mut start = 0;
    let mut chars = text.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        let last = chars.peek().is_none();
        if last || (matches!(c, '.' | '!' | '?' | '…' | '।') && chars.peek().is_some_and(|x| x.1 == ' ')) {
            let part = text[start..i + c.len_utf8()].trim();
            start = i + c.len_utf8();
            let from_source = language_score(part, &source).unwrap_or(0);
            if from_source == 0 || language_score(part, &target).unwrap_or(0) > from_source {
                kept.push(part);
            }
        }
    }
    kept.join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incremental_pieces_keep_repeated_short_words() {
        let mut text = String::new();
        for piece in ["The striker", "passes to", "the", "winger on", "the", "left and", "the", "crowd."] {
            text = merge_streaming(&text, piece, false, true);
        }
        assert_eq!(text, "The striker passes to the winger on the left and the crowd.");
        assert_eq!(merge_streaming("passes to the", "the winger", true, true), "passes to the winger", "a re-sent tail is not doubled");
    }

    #[test]
    fn snapshots_replace_extend_or_keep() {
        assert_eq!(merge_streaming("Where is the train station?", "Where is the railway station?", true, false), "Where is the railway station?");
        assert_eq!(merge_streaming("Where is this?", "It is nearby.", true, false), "Where is this? It is nearby.");
        assert_eq!(merge_streaming("we will meet at noon", "meet at", true, false), "we will meet at noon");
        assert_eq!(merge_streaming("go to the store", "go to the store", true, false), "go to the store");
    }

    #[test]
    fn a_repeated_caption_is_not_stuttered() {
        let mut text = String::new();
        for piece in ["Where is this", "Where is this", "Where is this?", "Where is this where is this"] {
            text = merge_streaming(&text, piece, false, true);
            assert!(!text.to_lowercase().contains("where is this where is this"), "{text}");
        }
        assert_eq!(text, "Where is this");
    }

    #[test]
    fn stutter_collapse_keeps_two_copies_of_a_word() {
        assert_eq!(collapse_stutter("please sit down please sit down"), "please sit down");
        assert_eq!(collapse_stutter("no no"), "no no");
        assert_eq!(collapse_stutter("go go go to the store"), "go go to the store");
        assert_eq!(collapse_stutter("I said go right now go right now right now"), "I said go right now");
        assert_eq!(collapse_stutter("谢谢谢谢"), "谢谢");
        assert_eq!(collapse_stutter("これは最初の文です。次の文です。"), "これは最初の文です。次の文です。");
        assert_eq!(merge_streaming("", "Get back Get back", false, true), "Get back Get back");
    }

    #[test]
    fn unspaced_latin_text_is_one_token() {
        // Per-character tokens would overlap "Hello" + "opportunity" on the "o".
        assert_eq!(merge_streaming("Hello", "opportunity", false, true), "Hello opportunity");
    }

    #[test]
    fn splits_a_finished_sentence_and_keeps_the_rest() {
        let split = |t| split_sentence(t).map(|(a, b)| format!("{a}|{b}"));
        assert_eq!(split("He shoots. He scores from outside the box").as_deref(), Some("He shoots.|He scores from outside the box"));
        assert_eq!(split("Hello world."), None);
        assert_eq!(split("Dr. Strange arrives. Next beat").as_deref(), Some("Dr. Strange arrives.|Next beat"));
        assert_eq!(split("It costs 3.5 dollars, approx. the same"), None);
        assert_eq!(split("これは文です。次の").as_deref(), Some("これは文です。|次の"));
        assert_eq!(split("\"Stop!\" he said").as_deref(), Some("\"Stop!\"|he said"));
    }

    #[test]
    fn splits_finished_prefix_and_keeps_incomplete_tail() {
        assert_eq!(split_finished_prefix(""), ("".into(), "".into()));
        assert_eq!(split_finished_prefix("..."), ("".into(), "...".into()));
        assert_eq!(split_finished_prefix("Hello world"), ("".into(), "Hello world".into()));
        assert_eq!(split_finished_prefix("Hello world."), ("Hello world.".into(), "".into()));
        assert_eq!(split_finished_prefix("\"Stop!\""), ("\"Stop!\"".into(), "".into()));
        assert_eq!(split_finished_prefix("First sentence. Second starts"), ("First sentence.".into(), "Second starts".into()));
        assert_eq!(split_finished_prefix("First sentence. Second sentence."), ("First sentence. Second sentence.".into(), "".into()));
        assert_eq!(split_finished_prefix("He met Dr."), ("".into(), "He met Dr.".into()));
        assert_eq!(split_finished_prefix("First. He met U.S."), ("First.".into(), "He met U.S.".into()));
        assert_eq!(split_finished_prefix("I was going..."), ("".into(), "I was going...".into()));
        assert_eq!(split_finished_prefix("これは文です。次の"), ("これは文です。".into(), "次の".into()));
        assert_eq!(split_finished_prefix("これは文です。"), ("これは文です。".into(), "".into()));
    }

    #[test]
    fn joins_continuations_with_exact_next_offset() {
        assert_eq!(join_continuation_with_offset("", "Next"), ("Next".into(), 0));
        assert_eq!(join_continuation_with_offset("Carry", ""), ("Carry".into(), 5));
        assert_eq!(join_continuation_with_offset("He dribbles", "past two."), ("He dribbles past two.".into(), 12));
        assert_eq!(join_continuation_with_offset("He dribbles", ". Next"), ("He dribbles. Next".into(), 11));
        assert_eq!(join_continuation_with_offset("He dribbles", ", then passes"), ("He dribbles, then passes".into(), 11));
        assert_eq!(join_continuation_with_offset("今日は", "天気です。"), ("今日は天気です。".into(), "今日は".len()));
        assert_eq!(join_continuation("He dribbles", "past two."), "He dribbles past two.");
    }

    #[test]
    fn committed_text_is_stripped_from_cumulative_text() {
        assert_eq!(text_after_committed("He shoots. He scores near the post", "He shoots."), "He scores near the post");
        assert_eq!(text_after_committed("He shoots.", "He shoots."), "");
        assert_eq!(text_after_committed("he shoots. Again", "He shoots."), "Again");
        assert_eq!(text_after_committed("and then", "He shoots."), "and then");
        // Live Gemini re-sent the turn with a space dropped.
        assert_eq!(text_after_committed("Hello everyone andwelcome to the show. Today we", "Hello everyone and welcome to the show."), "Today we");
        assert_eq!(text_after_committed("Help me", "He"), "Help me", "no cut inside a word");
        assert_eq!(text_after_committed("He said", "He"), "said");
        // The end of the turn re-sent it with corrected punctuation.
        assert_eq!(text_after_committed("Hello everyone, and welcome to the show. Thank you.", "Hello everyone and welcome to the show"), "Thank you.");
        assert_eq!(text_after_committed("これは文です。次の", "これは文です。"), "次の");
        // Live, Transcribe Live's last text for a 20 s turn changed words of lines already shown.
        let shown = "Buenas noches a todos. Hoy elReal Madrid recibe al Barcelona. Vinicius recibe por la izquierda. Pedri abre para Lamine Yamal, qué cara, recorta hacia adentro y dispara con la zurda.";
        let last = "Buenas noches a todos. Hoy el Real Madrid recibe al Barcelona.\n\nVinícius recibe por la izquierda. Pedri abre para Lamine Yamal, que encara, recorta hacia dentro y dispara con la zurda. El balón pasa muy cerca del palo.";
        assert_eq!(snapshot_after_committed(last, shown), "El balón pasa muy cerca del palo.");
        assert_eq!(snapshot_after_committed(last, &format!("{shown} El balón pasa muy cerca del palo.")), "");
        assert_eq!(snapshot_after_committed("Uno dos tres cuatro cinco seis", "Hoy el Real Madrid recibe al Barcelona."), "Uno dos tres cuatro cinco seis", "too different to cut");
        assert_eq!(snapshot_after_committed("We saw the goalkeeper. Then he dives.", "We saw the keeper."), "Then he dives.");
        assert_eq!(text_after_committed("He scores toward goal.", "He shoots toward goal."), "He scores toward goal.", "new translation pieces are not revised snapshots");
        assert_eq!(append_committed("He shoots.", "He scores."), "He shoots. He scores.");
    }

    #[test]
    fn stable_text_is_what_two_hypotheses_agree_on() {
        let split = |previous, stable, next| {
            let (stable, tentative) = stable_split(previous, stable, next);
            format!("{stable}|{tentative}")
        };
        assert_eq!(split("", "", "He shoots"), "|He shoots", "the first hypothesis has nothing stable");
        assert_eq!(split("He shoots", "", "He shoots the ball"), "He shoots| the ball", "growth: the agreed words become stable");
        assert_eq!(split("He shoots the bal", "He shoots", "He shoots the ball"), "He shoots the| ball", "a revised tail stays tentative");
        assert_eq!(split("He shoots the", "He shoots the", "He shoots the ball"), "He shoots the| ball");
        assert_eq!(split("He shoots", "He", "He shoots, and"), "He| shoots, and", "a word that gained punctuation is not agreed");
        assert_eq!(split("He shoots", "He shoots", "He shoots, and"), "He shoots|, and", "stable + tentative is the hypothesis exactly");
        // A revision inside the stable part: the stable text stays and does not shrink.
        assert_eq!(split("He shoots the ball", "He shoots the", "He shot the ball in"), "He shoots the| ball in");
        assert_eq!(split("He shoots the ball", "He shoots the", "He shot"), "He shoots the|", "a shorter revision adds nothing");
        assert_eq!(split("Hello everyone and welcome", "Hello everyone and welcome", "Hello everyone andwelcome to the show"), "Hello everyone and welcome| to the show", "a dropped space is matched by letters");
        assert_eq!(split("これは文", "", "これは文です"), "これは文|です", "text without spaces agrees per character");
        assert_eq!(split("これは文です", "これは文", "これが文です。次"), "これは文|です。次");
    }

    #[test]
    fn source_language_sentences_are_dropped() {
        let leak = "Esta ley aun vigente permite arrestar y deportar a migrantes";
        assert_eq!(drop_source_leaks(leak, "en", "es"), "");
        assert_eq!(drop_source_leaks("Cette loi est encore en vigueur après plus de deux siècles", "en", "fr"), "");
        assert_eq!(drop_source_leaks("Dieses Gesetz ist auch heute noch in Kraft und erlaubt es Migranten zu verhaften", "en", "de"), "");
        let mixed = "Esta ley sigue vigente hoy. That is when they ran the country a little tougher than we run it today";
        assert_eq!(drop_source_leaks(mixed, "es", "en"), "Esta ley sigue vigente hoy.");
    }

    #[test]
    fn text_without_source_markers_is_kept() {
        assert_eq!(drop_source_leaks("It is an incredible opportunity", "en", "es"), "It is an incredible opportunity");
        assert_eq!(drop_source_leaks("Gracias.", "es", "en"), "Gracias.");
        assert_eq!(drop_source_leaks("1930,", "hi", "es"), "1930,");
        assert_eq!(drop_source_leaks("La casa è bella", "it", "es"), "La casa è bella", "no marker list for the target");
        assert_eq!(drop_source_leaks(leak_free(), "en", "auto"), leak_free());
    }

    fn leak_free() -> &'static str {
        "Esta ley sigue vigente hoy"
    }
}
