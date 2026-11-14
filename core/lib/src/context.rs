//! Context learning, ported from doot's gateway (`caption-context.ts`, `context-hint.ts`,
//! `translation/gemini/provider.ts`). A small text model reads the recent captions, names the
//! show or match, and fixes proper-name spellings. The core then corrects names in finished
//! captions (`Learned::apply`) and biases the speech model (`Learned::speech_bias`).

use crate::config::{Secret, normalize_hint};
use crate::text::normalize;
use serde_json::{Value, json};
use std::cmp::Reverse;
use std::collections::{HashSet, VecDeque};
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::{Instant, timeout};
use tracing::{debug, warn};

/// Finished lines kept for the prompt (shown lines, and source lines).
const MAX_RECENT_LINES: usize = 12;
/// Names kept; the oldest goes first.
const MAX_NAMES: usize = 48;
const MIN_NAME_CHARS: usize = 2;
const MAX_NAME_CHARS: usize = 48;
/// Names put in the prompt, and spoken spellings put in the speech bias.
const MAX_LISTED_NAMES: usize = 24;
const MIN_LINES_FOR_INFER: usize = 2;
const MIN_CHARS_FOR_INFER: usize = 24;
const INFER_EVERY_FINALS: usize = 6;
const INFER_EVERY: Duration = Duration::from_secs(8);
/// doot's 1.5 s cut most live answers on 2026-11-14 (they took 1.2-3.5 s). The call runs beside
/// the captions, so a longer wait only delays name fixes.
const INFER_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a 429 without `Retry-After` pauses inference.
const DEFAULT_PAUSE: Duration = Duration::from_secs(60);
/// Finals queued for the learner; a full queue drops the newest note, not a caption.
const NOTE_QUEUE: usize = 64;
const MAX_OUTPUT_TOKENS: u32 = 512;
/// doot uses gemini-3.8-flash; on 2026-11-14 it hung or returned 503 in every live try.
const DEFAULT_ENDPOINT: &str = "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash:generateContent";
const SYSTEM_PROMPT: &str = "You identify the show, film, sport, or program in live captions and correct proper-name spellings. Reply with JSON only.";

// ---------- text model ----------

/// Why a text call failed. Messages never hold the key or a response body.
#[derive(Debug, thiserror::Error)]
pub enum TextError {
    /// HTTP 429. `retry_after` comes from the `Retry-After` header, when the server sent one.
    #[error("rate limited")]
    RateLimited { retry_after: Option<Duration> },
    #[error("{0}")]
    Failed(String),
}

/// A text model that answers one prompt with text. The learner sets the deadline.
pub trait TextModel: Send + Sync + 'static {
    fn generate(&self, system: &str, prompt: &str) -> impl Future<Output = Result<String, TextError>> + Send;
}

/// Gemini `generateContent`, set up as doot does: no thinking, temperature 0, JSON reply.
pub struct GeminiText {
    api_key: Secret,
    endpoint: String,
    client: reqwest::Client,
}

impl GeminiText {
    pub fn new(api_key: Secret) -> Self {
        Self { api_key, endpoint: DEFAULT_ENDPOINT.to_owned(), client: crate::http::client() }
    }

    /// Replaces the endpoint (tests use a local server).
    pub fn with_endpoint(mut self, endpoint: impl Into<String>) -> Self {
        self.endpoint = endpoint.into();
        self
    }

    /// Library errors can repeat the request URL, so the key is cut out of every message.
    fn failed(&self, error: impl ToString) -> TextError {
        let key = self.api_key.expose();
        let text = error.to_string();
        TextError::Failed(if key.is_empty() { text } else { text.replace(key, "***") })
    }
}

impl TextModel for GeminiText {
    async fn generate(&self, system: &str, prompt: &str) -> Result<String, TextError> {
        let body = json!({
            "systemInstruction": {"parts": [{"text": system}]},
            "contents": [{"parts": [{"text": prompt}]}],
            "generationConfig": {
                "temperature": 0,
                "maxOutputTokens": MAX_OUTPUT_TOKENS,
                "responseMimeType": "application/json",
                "thinkingConfig": {"thinkingBudget": 0},
            },
        });
        // The key goes in a header, not the URL, so URL logs never hold it.
        let response = self
            .client
            .post(&self.endpoint)
            .header("x-goog-api-key", self.api_key.expose())
            .json(&body)
            .send()
            .await
            .map_err(|e| self.failed(e))?;
        let status = response.status();
        if status.as_u16() == 429 {
            let retry_after = response
                .headers()
                .get(reqwest::header::RETRY_AFTER)
                .and_then(|value| value.to_str().ok())
                .and_then(|value| value.trim().parse().ok())
                .map(Duration::from_secs);
            return Err(TextError::RateLimited { retry_after });
        }
        if !status.is_success() {
            return Err(TextError::Failed(format!("HTTP {}", status.as_u16())));
        }
        let reply: Value = response.json().await.map_err(|e| self.failed(e))?;
        reply_text(&reply).ok_or_else(|| TextError::Failed("the reply had no text".into()))
    }
}

/// Joins the text parts of the first candidate.
fn reply_text(reply: &Value) -> Option<String> {
    let parts = reply["candidates"][0]["content"]["parts"].as_array()?;
    let texts: Vec<&str> = parts.iter().filter_map(|part| part["text"].as_str()).map(str::trim).filter(|t| !t.is_empty()).collect();
    (!texts.is_empty()).then(|| texts.join(" "))
}

// ---------- what was learned ----------

/// One corrected name. `heard` is lowercase; `spoken` is the spelling in the original speech.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LearnedName {
    pub heard: String,
    pub canonical: String,
    pub spoken: Option<String>,
}

/// Everything learned so far. It starts with the manual hint as the title; an inferred title
/// replaces it. The manual hint itself is never stored here: the host keeps it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Learned {
    pub title: String,
    pub names: Vec<LearnedName>,
}

impl Learned {
    /// Replaces each learned `heard` with its canonical spelling. Matches are whole words,
    /// ignore case, and the longest `heard` wins at each place. One pass: a replaced name is
    /// not matched again.
    pub fn apply(&self, text: &str) -> String {
        let mut pairs: Vec<(Vec<char>, &str)> = self
            .names
            .iter()
            .filter(|name| !name.heard.is_empty() && name.heard != name.canonical.to_lowercase())
            .map(|name| (name.heard.chars().map(fold).collect(), name.canonical.as_str()))
            .collect();
        if pairs.is_empty() {
            return text.to_owned();
        }
        pairs.sort_by_key(|(heard, _)| Reverse(heard.len()));
        let chars: Vec<char> = text.chars().collect();
        let mut out = String::with_capacity(text.len());
        let mut i = 0;
        while i < chars.len() {
            match pairs.iter().find(|(heard, _)| matches_word(&chars, i, heard)) {
                Some((heard, canonical)) => {
                    out.push_str(canonical);
                    i += heard.len();
                }
                None => {
                    out.push(chars[i]);
                    i += 1;
                }
            }
        }
        out
    }

    /// The hint for translation: the manual hint and the title, without a repeat, joined by ". ".
    pub fn translation_hint(&self, hint: &str) -> String {
        let mut parts: Vec<String> = Vec::new();
        for part in [normalize_hint(hint), self.title.clone()] {
            if !part.is_empty() && !parts.iter().any(|seen| seen.to_lowercase() == part.to_lowercase()) {
                parts.push(part);
            }
        }
        parts.join(". ")
    }

    /// The prompt for a speech model. Empty when there is neither a hint, a title, nor a name.
    pub fn speech_bias(&self, hint: &str) -> String {
        let focus = self.translation_hint(hint);
        let mut spoken: Vec<&str> = Vec::new();
        for word in self.names.iter().filter_map(|name| name.spoken.as_deref()) {
            if !spoken.contains(&word) {
                spoken.push(word);
            }
        }
        spoken.truncate(MAX_LISTED_NAMES);
        if focus.is_empty() && spoken.is_empty() {
            return String::new();
        }
        let watching = if focus.is_empty() { String::new() } else { format!("The listener is watching or listening to: {focus}. ") };
        let named = if spoken.is_empty() { String::new() } else { format!("Names heard so far: {}. ", spoken.join(", ")) };
        format!("{watching}{named}Prefer these spellings.")
    }

    /// Adds one answer. Returns true when anything changed.
    fn merge(&mut self, parsed: Parsed) -> bool {
        let before = self.clone();
        if let Some(title) = parsed.title {
            self.title = title;
        }
        let mut canonicals: HashSet<String> = self.names.iter().map(|name| name.canonical.to_lowercase()).collect();
        for pair in parsed.names {
            if canonicals.contains(&pair.heard) {
                // A better spelling of a learned name ("embappe → Mbappe", then "mbappe → Mbappé")
                // updates that name. A pair back to its own `heard` would loop, so it is skipped.
                let refined = self.names.iter_mut().find(|name| name.canonical.to_lowercase() == pair.heard && name.heard != pair.canonical.to_lowercase());
                if let Some(name) = refined {
                    name.canonical = pair.canonical.clone();
                    if pair.spoken.is_some() {
                        name.spoken = pair.spoken;
                    }
                    canonicals.insert(pair.canonical.to_lowercase());
                }
                continue;
            }
            let existing = self.names.iter().position(|name| name.heard == pair.heard);
            if existing.is_none() && self.names.len() >= MAX_NAMES {
                self.names.remove(0);
            }
            canonicals.insert(pair.canonical.to_lowercase());
            match self.names.iter_mut().find(|name| name.heard == pair.heard) {
                Some(name) => {
                    name.canonical = pair.canonical;
                    if pair.spoken.is_some() {
                        name.spoken = pair.spoken;
                    }
                }
                None => self.names.push(pair),
            }
        }
        *self != before
    }
}

/// Lowercase one character, one-to-one, so a text and a name compare by position.
fn fold(c: char) -> char {
    c.to_lowercase().next().unwrap_or(c)
}

/// Characters that glue to a name, so "Al" does not match inside "Alto" or "Al-Hilal". Other
/// non-ASCII characters, such as the Devanagari virama in "अल्प", count as part of a word unless
/// they are spaces or punctuation.
fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || matches!(c, '_' | '\'' | '-') || (!c.is_ascii() && !c.is_whitespace() && !is_punctuation(c))
}

/// Non-ASCII punctuation: Latin-1 signs (« » ¿ ¡ ·), general and CJK punctuation, the
/// Devanagari danda, and full-width ASCII punctuation.
fn is_punctuation(c: char) -> bool {
    matches!(c, '\u{A0}'..='\u{BF}' | '\u{D7}' | '\u{F7}' | '\u{2000}'..='\u{206F}' | '\u{3000}'..='\u{303F}' | '\u{964}' | '\u{965}' | '\u{FF01}'..='\u{FF0F}' | '\u{FF1A}'..='\u{FF20}')
}

/// True when `heard` (already folded) stands as a whole word at `at`, ignoring case.
/// It works on characters, so text in any script is safe.
fn matches_word(chars: &[char], at: usize, heard: &[char]) -> bool {
    let end = at + heard.len();
    end <= chars.len()
        && chars[at..end].iter().zip(heard).all(|(c, h)| fold(*c) == *h)
        && (at == 0 || !is_word_char(chars[at - 1]))
        && (end == chars.len() || !is_word_char(chars[end]))
}

// ---------- reading the model's answer ----------

/// A checked answer: an optional title and names that all appear in the captions.
struct Parsed {
    title: Option<String>,
    names: Vec<LearnedName>,
}

/// Reads bare JSON or a fenced block. `None` means the text is not JSON. `lines` are the
/// captions that were sent: a name that is not in them is dropped.
fn parse_reply(text: &str, lines: &[String]) -> Option<Parsed> {
    let value: Value = serde_json::from_str(strip_fence(text)).ok()?;
    let title = value["title"].as_str().map(normalize_hint).filter(|title| !title.is_empty());
    let haystack = lines.join("\n").to_lowercase();
    let mut names: Vec<LearnedName> = Vec::new();
    for entry in value["names"].as_array().into_iter().flatten() {
        let (Some(heard), Some(canonical)) = (clean_name(&entry["heard"]), clean_name(&entry["canonical"])) else { continue };
        let heard = heard.to_lowercase();
        if heard == canonical.to_lowercase() || !haystack.contains(&heard) || names.iter().any(|name| name.heard == heard) {
            continue;
        }
        names.push(LearnedName { heard, canonical, spoken: clean_name(&entry["spoken"]) });
        if names.len() >= MAX_NAMES {
            break;
        }
    }
    Some(Parsed { title, names })
}

/// Removes a surrounding ```json fence, if there is one.
fn strip_fence(text: &str) -> &str {
    let text = text.trim();
    let Some(inner) = text.strip_prefix("```").and_then(|rest| rest.strip_suffix("```")) else { return text };
    let inner = inner.trim_start();
    let inner = match inner.get(..4) {
        Some(tag) if tag.eq_ignore_ascii_case("json") => &inner[4..],
        _ => inner,
    };
    inner.trim()
}

/// A name with collapsed whitespace and 2 to 48 characters.
fn clean_name(value: &Value) -> Option<String> {
    let name = normalize(value.as_str()?);
    (MIN_NAME_CHARS..=MAX_NAME_CHARS).contains(&name.chars().count()).then_some(name)
}

// ---------- the request ----------

/// Builds the user prompt, line for line as doot's `contextPrompt`.
fn prompt(label: &str, hint: &str, learned: &Learned, lines: &[String], sources: &[String]) -> String {
    let known: Vec<String> = learned.names.iter().take(MAX_LISTED_NAMES).map(|n| format!("{} → {}", n.heard, n.canonical)).collect();
    let known = if known.is_empty() { "(none)".to_owned() } else { known.join("; ") };
    let numbered = |lines: &[String]| lines.iter().enumerate().map(|(i, line)| format!("{}. {line}", i + 1)).collect::<Vec<_>>().join("\n");
    let mut out = vec![
        r#"Return JSON {"title": string|null, "names": [{"heard": string, "canonical": string, "spoken": string}]}."#.to_owned(),
        format!("Captions are in {label}. Use official {label} spellings (Yhwach not Yohaba; Kylian Mbappé not Mbappe)."),
        "Only include names that appear in the captions. Skip if unsure. Do not invent names.".to_owned(),
        "heard is the spelling as it appears; canonical is the official form.".to_owned(),
        "spoken is the official spelling in the language and script of the original speech below; omit it if unsure.".to_owned(),
        format!("User hint: {}", if hint.is_empty() { "(none)" } else { hint }),
        format!("Already identified title: {}", if learned.title.is_empty() { "(unknown)" } else { &learned.title }),
        format!("Already known names: {known}"),
        "Recent captions:".to_owned(),
        numbered(lines),
    ];
    if !sources.is_empty() {
        out.push("Original speech (as recognized, names may be misheard):".to_owned());
        out.push(numbered(sources));
    }
    out.join("\n")
}

/// English name of a language code, for the prompt. Codes outside the table (or "pt-BR") use
/// their first part; an unknown code is used as it is.
fn language_label(code: &str) -> String {
    const LABELS: &[(&str, &str)] = &[
        ("auto", "Auto detect"), ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
        ("it", "Italian"), ("pt", "Portuguese"), ("ja", "Japanese"), ("ko", "Korean"), ("zh", "Chinese"),
        ("ar", "Arabic"), ("ru", "Russian"), ("nl", "Dutch"), ("pl", "Polish"), ("tr", "Turkish"),
        ("vi", "Vietnamese"), ("th", "Thai"), ("id", "Indonesian"), ("af", "Afrikaans"), ("ak", "Akan"),
        ("sq", "Albanian"), ("am", "Amharic"), ("hy", "Armenian"), ("az", "Azerbaijani"), ("eu", "Basque"),
        ("be", "Belarusian"), ("bg", "Bulgarian"), ("my", "Burmese"), ("ca", "Catalan"), ("hr", "Croatian"),
        ("cs", "Czech"), ("da", "Danish"), ("et", "Estonian"), ("fil", "Filipino"), ("fi", "Finnish"),
        ("gl", "Galician"), ("ka", "Georgian"), ("el", "Greek"), ("ha", "Hausa"), ("he", "Hebrew"),
        ("hu", "Hungarian"), ("is", "Icelandic"), ("jv", "Javanese"), ("kk", "Kazakh"), ("km", "Khmer"),
        ("rw", "Kinyarwanda"), ("lo", "Lao"), ("lv", "Latvian"), ("lt", "Lithuanian"), ("mk", "Macedonian"),
        ("ms", "Malay"), ("mn", "Mongolian"), ("no", "Norwegian"), ("fa", "Persian"), ("ro", "Romanian"),
        ("sr", "Serbian"), ("si", "Sinhala"), ("sk", "Slovak"), ("sl", "Slovenian"), ("su", "Sundanese"),
        ("sw", "Swahili"), ("sv", "Swedish"), ("uk", "Ukrainian"), ("uz", "Uzbek"), ("zu", "Zulu"),
        ("hi", "Hindi"), ("bn", "Bengali"), ("gu", "Gujarati"), ("kn", "Kannada"), ("ml", "Malayalam"),
        ("mr", "Marathi"), ("od", "Odia"), ("pa", "Punjabi"), ("ta", "Tamil"), ("te", "Telugu"),
        ("as", "Assamese"), ("ur", "Urdu"), ("ne", "Nepali"), ("kok", "Konkani"), ("ks", "Kashmiri"),
        ("sd", "Sindhi"), ("sa", "Sanskrit"), ("sat", "Santali"), ("mni", "Manipuri"), ("brx", "Bodo"),
        ("mai", "Maithili"), ("doi", "Dogri"),
    ];
    let primary = code.split(['-', '_']).next().unwrap_or(code).to_lowercase();
    LABELS.iter().find(|(c, _)| *c == primary).map_or_else(|| code.to_owned(), |(_, label)| (*label).to_owned())
}

// ---------- the learner ----------

/// What the learner loop needs besides the model.
struct Settings {
    hint: String,
    label: String,
    deadline: Duration,
}

/// What one inference call came to.
enum Outcome {
    Parsed(Parsed),
    /// A 429: no calls until this long has passed.
    Pause(Duration),
    Failed,
}

/// Recent finished lines and the trigger rules.
#[derive(Default)]
struct Window {
    shown: VecDeque<String>,
    sources: VecDeque<String>,
    finals_since_run: usize,
    last_run: Option<Instant>,
    paused_until: Option<Instant>,
}

impl Window {
    /// Keeps the line shown to the user and, when it differs, the source line.
    fn note(&mut self, source: &str, shown: &str) {
        let (source, shown) = (normalize(source), normalize(shown));
        if shown.is_empty() {
            return;
        }
        if !source.is_empty() && source != shown {
            push_capped(&mut self.sources, source);
        }
        push_capped(&mut self.shown, shown);
        self.finals_since_run += 1;
    }

    /// True when enough text is here, no pause is on, and the last run is old or far back.
    fn due(&self, now: Instant) -> bool {
        let chars: usize = self.shown.iter().map(|line| line.chars().count()).sum();
        if self.shown.len() < MIN_LINES_FOR_INFER && chars < MIN_CHARS_FOR_INFER {
            return false;
        }
        if self.paused_until.is_some_and(|until| now < until) {
            return false;
        }
        match self.last_run {
            None => true,
            Some(at) => self.finals_since_run >= INFER_EVERY_FINALS || now.duration_since(at) >= INFER_EVERY,
        }
    }
}

fn push_capped(lines: &mut VecDeque<String>, line: String) {
    if lines.len() >= MAX_RECENT_LINES {
        lines.pop_front();
    }
    lines.push_back(line);
}

/// Sends finished captions to the learner. Dropping it stops the learner.
pub struct ContextHandle {
    notes: mpsc::Sender<(String, String)>,
}

impl ContextHandle {
    /// Reports a finished caption: the source text and the text shown to the user (the
    /// translation, or the source again when there is none). It never blocks; a full queue
    /// drops the note.
    pub fn note_final(&self, source: &str, shown: &str) {
        if self.notes.try_send((source.to_owned(), shown.to_owned())).is_err() {
            debug!("context learning: a note was dropped");
        }
    }
}

/// Starts the learner on the current tokio runtime. `hint` is the manual "What's playing?"
/// hint. `target_lang` is the language of the shown captions: the target when translating,
/// else the source. The receiver holds what was learned and changes only when it changes.
pub fn spawn<M: TextModel>(model: M, hint: &str, target_lang: &str) -> (ContextHandle, watch::Receiver<Learned>) {
    spawn_with_deadline(model, hint, target_lang, INFER_TIMEOUT)
}

/// Like `spawn`, with another deadline for each call. Live checks use it for a slow model.
pub fn spawn_with_deadline<M: TextModel>(model: M, hint: &str, target_lang: &str, deadline: Duration) -> (ContextHandle, watch::Receiver<Learned>) {
    let hint = normalize_hint(hint);
    let (learned_tx, learned_rx) = watch::channel(Learned { title: hint.clone(), names: Vec::new() });
    let (notes, notes_rx) = mpsc::channel(NOTE_QUEUE);
    tokio::spawn(run(Arc::new(model), Settings { hint, label: language_label(target_lang), deadline }, notes_rx, learned_tx));
    (ContextHandle { notes }, learned_rx)
}

/// The learner loop: collects notes, runs at most one call at a time, and merges its answer.
/// It ends when the handle is dropped; a call still running then is cancelled and ignored.
async fn run<M: TextModel>(model: Arc<M>, settings: Settings, mut notes: mpsc::Receiver<(String, String)>, learned: watch::Sender<Learned>) {
    let Settings { hint, label, deadline } = settings;
    let mut window = Window::default();
    let mut job: Option<JoinHandle<Outcome>> = None;
    loop {
        tokio::select! {
            note = notes.recv() => {
                let Some((source, shown)) = note else { break };
                window.note(&source, &shown);
            }
            outcome = finished(&mut job) => {
                job = None;
                match outcome {
                    Outcome::Parsed(parsed) => {
                        learned.send_if_modified(|learned| learned.merge(parsed));
                    }
                    Outcome::Pause(wait) => {
                        warn!("context learning: rate limited, paused for {} s", wait.as_secs());
                        window.paused_until = Some(Instant::now() + wait);
                    }
                    Outcome::Failed => {}
                }
            }
        }
        if job.is_none() && window.due(Instant::now()) {
            let now = Instant::now();
            window.last_run = Some(now);
            window.finals_since_run = 0;
            let lines: Vec<String> = window.shown.iter().cloned().collect();
            let sources: Vec<String> = window.sources.iter().cloned().collect();
            let text = prompt(&label, &hint, &learned.borrow(), &lines, &sources);
            job = Some(tokio::spawn(infer(model.clone(), text, lines, deadline)));
        }
    }
    if let Some(job) = job {
        job.abort();
    }
}

/// Waits for the running call; waits forever when there is none.
async fn finished(job: &mut Option<JoinHandle<Outcome>>) -> Outcome {
    match job {
        Some(handle) => handle.await.unwrap_or(Outcome::Failed),
        None => std::future::pending().await,
    }
}

/// One call with the deadline. Every failure is logged without the reply body and ignored.
async fn infer<M: TextModel>(model: Arc<M>, prompt: String, lines: Vec<String>, deadline: Duration) -> Outcome {
    match timeout(deadline, model.generate(SYSTEM_PROMPT, &prompt)).await {
        Err(_) => debug!("context learning: the call timed out"),
        Ok(Err(TextError::RateLimited { retry_after })) => return Outcome::Pause(retry_after.unwrap_or(DEFAULT_PAUSE)),
        Ok(Err(error)) => debug!("context learning: the call failed: {error}"),
        Ok(Ok(text)) => match parse_reply(&text, &lines) {
            Some(parsed) => return Outcome::Parsed(parsed),
            None => debug!("context learning: the reply was not JSON"),
        },
    }
    Outcome::Failed
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// A scripted model: records prompts, waits `delay`, then returns the next reply.
    #[derive(Clone, Default)]
    struct Fake {
        prompts: Arc<Mutex<Vec<String>>>,
        replies: Arc<Mutex<VecDeque<Result<String, TextError>>>>,
        delay: Duration,
        running: Arc<AtomicUsize>,
        most_running: Arc<AtomicUsize>,
    }

    impl Fake {
        fn replying(replies: Vec<Result<String, TextError>>) -> Self {
            Self { replies: Arc::new(Mutex::new(replies.into())), ..Self::default() }
        }
        fn calls(&self) -> usize {
            self.prompts.lock().unwrap().len()
        }
    }

    impl TextModel for Fake {
        async fn generate(&self, system: &str, prompt: &str) -> Result<String, TextError> {
            assert_eq!(system, SYSTEM_PROMPT);
            self.prompts.lock().unwrap().push(prompt.to_owned());
            let now = self.running.fetch_add(1, Ordering::SeqCst) + 1;
            self.most_running.fetch_max(now, Ordering::SeqCst);
            tokio::time::sleep(self.delay).await;
            self.running.fetch_sub(1, Ordering::SeqCst);
            self.replies.lock().unwrap().pop_front().unwrap_or_else(|| Ok("{}".into()))
        }
    }

    const MBAPPE: &str = r#"{"title":"Real Madrid match","names":[{"heard":"Embappe","canonical":"Mbappé","spoken":"Mbappé"}]}"#;

    /// Lets the learner task and its call run; paused time moves on by itself when all tasks wait.
    async fn settle() {
        tokio::time::sleep(Duration::from_millis(1)).await;
    }

    async fn finals(handle: &ContextHandle, count: usize) {
        for i in 0..count {
            handle.note_final("", &format!("Embappe scores {i}"));
        }
        settle().await;
    }

    fn lines(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_owned()).collect()
    }

    fn name(heard: &str, canonical: &str) -> LearnedName {
        LearnedName { heard: heard.into(), canonical: canonical.into(), spoken: None }
    }

    fn learned(names: &[(&str, &str)]) -> Learned {
        Learned { title: String::new(), names: names.iter().map(|(h, c)| name(h, c)).collect() }
    }

    // ---------- trigger rules ----------

    #[tokio::test(start_paused = true)]
    async fn first_run_needs_two_lines_or_24_characters() {
        let fake = Fake::default();
        let (handle, _rx) = spawn(fake.clone(), "", "en");
        handle.note_final("", "Short line");
        settle().await;
        assert_eq!(fake.calls(), 0, "one short line is not enough");
        handle.note_final("", "Another one");
        settle().await;
        assert_eq!(fake.calls(), 1, "two lines start the first run");

        let fake = Fake::default();
        let (handle, _rx) = spawn(fake.clone(), "", "en");
        handle.note_final("", "One single line of 24+ chars");
        settle().await;
        assert_eq!(fake.calls(), 1, "one long line is enough");
    }

    #[tokio::test(start_paused = true)]
    async fn next_run_waits_for_six_finals_or_eight_seconds() {
        let fake = Fake::default();
        let (handle, _rx) = spawn(fake.clone(), "", "en");
        finals(&handle, 2).await;
        assert_eq!(fake.calls(), 1);
        finals(&handle, 5).await;
        assert_eq!(fake.calls(), 1, "five finals are not enough");
        finals(&handle, 1).await;
        assert_eq!(fake.calls(), 2, "the sixth final runs again");

        tokio::time::sleep(Duration::from_secs(7)).await;
        finals(&handle, 1).await;
        assert_eq!(fake.calls(), 2, "7 s and one final: still waiting");
        tokio::time::sleep(Duration::from_secs(1)).await;
        finals(&handle, 1).await;
        assert_eq!(fake.calls(), 3, "8 s after the last run, one final runs again");
    }

    #[tokio::test(start_paused = true)]
    async fn only_one_call_runs_at_a_time_and_the_trigger_is_checked_after_it() {
        let fake = Fake { delay: Duration::from_secs(1), ..Fake::default() };
        let (handle, _rx) = spawn(fake.clone(), "", "en");
        finals(&handle, 2).await;
        assert_eq!(fake.calls(), 1);
        finals(&handle, 6).await;
        assert_eq!(fake.calls(), 1, "a call is in flight");
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_eq!(fake.calls(), 2, "after the call, six finals have waited, so it runs again");
        assert_eq!(fake.most_running.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn a_slow_call_is_cut_at_the_deadline() {
        let fake = Fake { delay: INFER_TIMEOUT * 2, replies: Fake::replying(vec![Ok(MBAPPE.into())]).replies, ..Fake::default() };
        let (handle, rx) = spawn(fake.clone(), "", "en");
        finals(&handle, 2).await;
        tokio::time::sleep(INFER_TIMEOUT * 3).await;
        assert!(rx.borrow().names.is_empty(), "a late answer is not used");
    }

    #[tokio::test(start_paused = true)]
    async fn rate_limit_pauses_for_retry_after_or_a_minute() {
        for (retry_after, pause) in [(Some(Duration::from_secs(30)), 30), (None, 60)] {
            let fake = Fake::replying(vec![Err(TextError::RateLimited { retry_after })]);
            let (handle, _rx) = spawn(fake.clone(), "", "en");
            finals(&handle, 2).await;
            assert_eq!(fake.calls(), 1);
            tokio::time::sleep(Duration::from_secs(pause - 2)).await;
            finals(&handle, 6).await;
            assert_eq!(fake.calls(), 1, "paused");
            tokio::time::sleep(Duration::from_secs(2)).await;
            finals(&handle, 1).await;
            assert_eq!(fake.calls(), 2, "the pause is over after {pause} s");
        }
    }

    #[tokio::test(start_paused = true)]
    async fn errors_and_bad_replies_are_ignored() {
        let fake = Fake::replying(vec![Err(TextError::Failed("HTTP 500".into())), Ok("not json".into()), Ok(MBAPPE.into())]);
        let (handle, rx) = spawn(fake.clone(), "", "en");
        for _ in 0..3 {
            finals(&handle, 6).await;
        }
        assert_eq!(fake.calls(), 3);
        assert_eq!(rx.borrow().names.len(), 1, "the third call still worked");
    }

    #[tokio::test(start_paused = true)]
    async fn an_answer_after_shutdown_is_ignored() {
        let fake = Fake { delay: Duration::from_secs(1), replies: Fake::replying(vec![Ok(MBAPPE.into())]).replies, ..Fake::default() };
        let (handle, rx) = spawn(fake.clone(), "", "en");
        finals(&handle, 2).await;
        drop(handle);
        tokio::time::sleep(Duration::from_secs(3)).await;
        assert_eq!(*rx.borrow(), Learned::default());
    }

    #[tokio::test(start_paused = true)]
    async fn the_receiver_changes_only_when_something_was_learned() {
        let fake = Fake::replying(vec![Ok(MBAPPE.into()), Ok(MBAPPE.into())]);
        let (handle, mut rx) = spawn(fake.clone(), "", "en");
        finals(&handle, 2).await;
        assert!(rx.has_changed().unwrap());
        rx.mark_unchanged();
        finals(&handle, 6).await;
        assert_eq!(fake.calls(), 2);
        assert!(!rx.has_changed().unwrap(), "the same answer is no change");
        let learned = rx.borrow().clone();
        assert_eq!(learned.apply("Embappe scores"), "Mbappé scores");
    }

    #[tokio::test(start_paused = true)]
    async fn the_prompt_has_the_hint_title_names_and_numbered_lines() {
        let fake = Fake::replying(vec![Ok(MBAPPE.into())]);
        let (handle, _rx) = spawn(fake.clone(), "  La   Liga ", "pt-BR");
        handle.note_final("Embappe marca", "Embappe marca");
        handle.note_final("Hola mundo", "Hello world");
        settle().await;
        let first = fake.prompts.lock().unwrap()[0].clone();
        let expected = [
            r#"Return JSON {"title": string|null, "names": [{"heard": string, "canonical": string, "spoken": string}]}."#,
            "Captions are in Portuguese. Use official Portuguese spellings (Yhwach not Yohaba; Kylian Mbappé not Mbappe).",
            "Only include names that appear in the captions. Skip if unsure. Do not invent names.",
            "heard is the spelling as it appears; canonical is the official form.",
            "spoken is the official spelling in the language and script of the original speech below; omit it if unsure.",
            "User hint: La Liga",
            "Already identified title: La Liga",
            "Already known names: (none)",
            "Recent captions:",
            "1. Embappe marca",
            "2. Hello world",
            "Original speech (as recognized, names may be misheard):",
            "1. Hola mundo",
        ];
        assert_eq!(first, expected.join("\n"), "a source line equal to the shown line is left out");

        finals(&handle, 6).await;
        let second = fake.prompts.lock().unwrap()[1].clone();
        assert!(second.contains("Already identified title: Real Madrid match"));
        assert!(second.contains("Already known names: embappe → Mbappé"));
        assert!(second.contains("Original speech (as recognized, names may be misheard):\n1. Hola mundo"));
    }

    #[test]
    fn the_prompt_without_hint_or_source_uses_the_placeholders() {
        let text = prompt("English", "", &Learned::default(), &lines(&["a b"]), &[]);
        assert!(text.contains("User hint: (none)\nAlready identified title: (unknown)\nAlready known names: (none)\nRecent captions:\n1. a b"));
        assert!(!text.contains("Original speech"));
    }

    #[test]
    fn language_labels_use_the_first_part_of_the_code() {
        assert_eq!(language_label("hi"), "Hindi");
        assert_eq!(language_label("pt-BR"), "Portuguese");
        assert_eq!(language_label("xx-YY"), "xx-YY");
    }

    // ---------- parsing ----------

    fn parse(text: &str, captions: &[&str]) -> Parsed {
        parse_reply(text, &lines(captions)).expect("valid JSON")
    }

    #[test]
    fn parses_bare_and_fenced_json() {
        let captions = ["Embappe scores"];
        for text in [MBAPPE.to_owned(), format!("```json\n{MBAPPE}\n```"), format!("  ```JSON {MBAPPE}```  "), format!("```\n{MBAPPE}\n```")] {
            let parsed = parse(&text, &captions);
            assert_eq!(parsed.title.as_deref(), Some("Real Madrid match"));
            assert_eq!(parsed.names, [LearnedName { heard: "embappe".into(), canonical: "Mbappé".into(), spoken: Some("Mbappé".into()) }]);
        }
    }

    #[test]
    fn bad_json_is_none() {
        assert!(parse_reply("Sure! Here you go", &[]).is_none());
        assert!(parse_reply("```json\n{oops\n```", &[]).is_none());
        let parsed = parse_reply("[1, 2]", &[]).unwrap();
        assert!(parsed.title.is_none() && parsed.names.is_empty());
    }

    #[test]
    fn title_is_collapsed_capped_and_empty_is_ignored() {
        let long = "x".repeat(200);
        assert_eq!(parse(r#"{"title":"  Real \n Madrid  "}"#, &[]).title.as_deref(), Some("Real Madrid"));
        assert_eq!(parse(&format!(r#"{{"title":"{long}"}}"#), &[]).title.unwrap().chars().count(), 80);
        assert!(parse(r#"{"title":"   "}"#, &[]).title.is_none());
        assert!(parse(r#"{"title":null}"#, &[]).title.is_none());
    }

    #[test]
    fn names_are_checked() {
        let long = "y".repeat(49);
        let text = format!(
            r#"{{"names":[
                {{"heard":"Embappe","canonical":"Mbappé"}},
                {{"heard":"EMBAPPE","canonical":"Mbappe Two"}},
                {{"heard":"Vinicius","canonical":"vinicius"}},
                {{"heard":"Nobody","canonical":"Somebody"}},
                {{"heard":"a","canonical":"Bee"}},
                {{"heard":"Carvajal","canonical":"{long}"}},
                {{"heard":"Kroos","canonical":"Toni  Kroos","spoken":"x"}},
                {{"heard":7,"canonical":"Seven"}}
            ]}}"#
        );
        let parsed = parse(&text, &["embappe, vinicius, Carvajal and kroos play"]);
        let got: Vec<_> = parsed.names.iter().map(|n| (n.heard.as_str(), n.canonical.as_str(), n.spoken.as_deref())).collect();
        assert_eq!(got, [("embappe", "Mbappé", None), ("kroos", "Toni Kroos", None)]);
    }

    #[test]
    fn at_most_48_names_are_read() {
        let captions: Vec<String> = (0..60).map(|i| format!("name{i:02}")).collect();
        let entries: Vec<String> = (0..60).map(|i| format!(r#"{{"heard":"name{i:02}","canonical":"Name Number {i:02}"}}"#)).collect();
        let parsed = parse_reply(&format!(r#"{{"names":[{}]}}"#, entries.join(",")), &captions).unwrap();
        assert_eq!(parsed.names.len(), 48);
    }

    // ---------- merging ----------

    fn parsed(title: Option<&str>, names: &[(&str, &str, Option<&str>)]) -> Parsed {
        let names = names.iter().map(|(h, c, s)| LearnedName { heard: (*h).into(), canonical: (*c).into(), spoken: s.map(Into::into) }).collect();
        Parsed { title: title.map(Into::into), names }
    }

    #[test]
    fn a_new_title_replaces_the_old_one_and_the_manual_hint_stays() {
        let mut state = Learned { title: "La Liga".into(), names: vec![] };
        assert!(state.merge(parsed(Some("Real Madrid v Barcelona"), &[])));
        assert_eq!(state.title, "Real Madrid v Barcelona");
        assert!(!state.merge(parsed(None, &[])), "no title, no change");
        assert_eq!(state.title, "Real Madrid v Barcelona");
        assert_eq!(state.translation_hint("La Liga"), "La Liga. Real Madrid v Barcelona");
    }

    #[test]
    fn a_known_canonical_can_be_refined_but_not_turned_back_and_a_new_canonical_overwrites() {
        let mut state = Learned::default();
        state.merge(parsed(None, &[("embappe", "Mbappe", None)]));
        assert!(!state.merge(parsed(None, &[("mbappe", "Embappe", None)])), "a pair back to its own heard would loop");
        assert!(state.merge(parsed(None, &[("mbappe", "Mbappé", None)])), "corrected captions can still be refined");
        assert_eq!(state.names, [name("embappe", "Mbappé")]);
        assert!(state.merge(parsed(None, &[("embappe", "Kylian Mbappé", Some("Mbappé"))])));
        assert_eq!(state.names, [LearnedName { heard: "embappe".into(), canonical: "Kylian Mbappé".into(), spoken: Some("Mbappé".into()) }]);
        assert!(!state.merge(parsed(None, &[("embappe", "Kylian Mbappé", Some("Mbappé"))])));
    }

    #[test]
    fn the_oldest_name_goes_first_at_48() {
        let mut state = Learned::default();
        let names: Vec<(String, String)> = (0..48).map(|i| (format!("heard{i:02}"), format!("Canon{i:02}"))).collect();
        let refs: Vec<(&str, &str, Option<&str>)> = names.iter().map(|(h, c)| (h.as_str(), c.as_str(), None)).collect();
        state.merge(parsed(None, &refs));
        assert_eq!(state.names.len(), 48);
        state.merge(parsed(None, &[("newname", "New Name", None)]));
        assert_eq!(state.names.len(), 48);
        assert_eq!(state.names[0].heard, "heard01");
        assert_eq!(state.names[47].heard, "newname");
        state.merge(parsed(None, &[("heard05", "Changed", None)]));
        assert_eq!(state.names.len(), 48, "a changed canonical does not evict");
        assert_eq!(state.names[0].heard, "heard01");
    }

    // ---------- apply ----------

    #[test]
    fn apply_replaces_whole_words_ignoring_case() {
        let state = learned(&[("embappe", "Mbappé"), ("al", "Al Nassr")]);
        assert_eq!(state.apply("EMBAPPE and embappe, Embappe! Al Alto Al-Hilal Al's al"), "Mbappé and Mbappé, Mbappé! Al Nassr Alto Al-Hilal Al's Al Nassr");
        assert_eq!(state.apply("embappes (embappe)"), "embappes (Mbappé)");
    }

    #[test]
    fn apply_tries_the_longest_heard_first() {
        let state = learned(&[("real", "Royal"), ("real madrid", "Real Madrid CF")]);
        assert_eq!(state.apply("real madrid beat real"), "Real Madrid CF beat Royal");
    }

    #[test]
    fn apply_is_safe_for_other_scripts() {
        let state = learned(&[("योहाबा", "यॉहवाक"), ("东京", "東京"), ("café", "Café Royal"), ("müller", "Mueller")]);
        assert_eq!(state.apply("यह योहाबा है। योहाबाने नहीं"), "यह यॉहवाक है। योहाबाने नहीं");
        assert_eq!(state.apply("东京。去 东京，我去东京很大"), "東京。去 東京，我去东京很大");
        assert_eq!(state.apply("Un CAFÉ, un cafés; MÜLLER"), "Un Café Royal, un cafés; Mueller");
        let al = learned(&[("अल", "Al")]);
        assert_eq!(al.apply("अल्प अल। «अल»"), "अल्प Al। «Al»", "a virama continues the word; a danda and quotes end it");
        assert_eq!(state.apply(""), "");
    }

    #[test]
    fn apply_with_no_names_returns_the_text() {
        assert_eq!(Learned::default().apply("anything at all"), "anything at all");
    }

    // ---------- speech bias ----------

    #[test]
    fn speech_bias_follows_doot() {
        let mut state = Learned::default();
        assert_eq!(state.speech_bias(""), "");
        assert_eq!(state.speech_bias(" La  Liga "), "The listener is watching or listening to: La Liga. Prefer these spellings.");
        state.title = "la liga".into();
        assert_eq!(state.speech_bias("La Liga"), "The listener is watching or listening to: La Liga. Prefer these spellings.");
        state.title = "El Clásico".into();
        state.names = vec![
            LearnedName { spoken: Some("Mbappé".into()), ..name("embappe", "Mbappé") },
            LearnedName { spoken: Some("Mbappé".into()), ..name("embape", "Mbappé") },
            LearnedName { spoken: Some("योहवाक".into()), ..name("yohaba", "Yhwach") },
            name("nobody", "Somebody"),
        ];
        assert_eq!(
            state.speech_bias("La Liga"),
            "The listener is watching or listening to: La Liga. El Clásico. Names heard so far: Mbappé, योहवाक. Prefer these spellings."
        );
        state.title = String::new();
        assert_eq!(state.speech_bias(""), "Names heard so far: Mbappé, योहवाक. Prefer these spellings.");
    }

    #[test]
    fn speech_bias_lists_at_most_24_names() {
        let names = (0..30).map(|i| LearnedName { spoken: Some(format!("S{i:02}")), ..name(&format!("h{i:02}"), "Canon") }).collect();
        let bias = Learned { title: String::new(), names }.speech_bias("");
        assert!(bias.contains("S23") && !bias.contains("S24"));
    }

    // ---------- GeminiText ----------

    /// One canned HTTP/1.1 reply on a loopback socket. Returns the URL and the request it got.
    fn serve_once(status_line: &'static str, headers: &'static str, body: String) -> (String, std::sync::mpsc::Receiver<(String, String)>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/v1beta/models/m:generateContent", listener.local_addr().unwrap());
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            let mut data = Vec::new();
            let mut chunk = [0u8; 4096];
            let (head_end, length) = loop {
                let n = socket.read(&mut chunk).unwrap();
                data.extend_from_slice(&chunk[..n]);
                let text = String::from_utf8_lossy(&data).to_string();
                if let Some(end) = text.find("\r\n\r\n") {
                    let length = text[..end].to_lowercase().lines().find_map(|l| l.strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap())).unwrap_or(0);
                    break (end + 4, length);
                }
                assert!(n > 0, "the client closed early");
            };
            while data.len() < head_end + length {
                let n = socket.read(&mut chunk).unwrap();
                data.extend_from_slice(&chunk[..n]);
            }
            let text = String::from_utf8_lossy(&data).to_string();
            let _ = tx.send((text[..head_end].to_owned(), text[head_end..].to_owned()));
            let reply = format!("HTTP/1.1 {status_line}\r\n{headers}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            socket.write_all(reply.as_bytes()).unwrap();
        });
        (url, rx)
    }

    #[tokio::test]
    async fn gemini_text_sends_the_request_in_doots_shape() {
        let reply = json!({"candidates": [{"content": {"parts": [{"text": "{\"title\":null}"}]}}]}).to_string();
        let (url, request) = serve_once("200 OK", "", reply);
        let model = GeminiText::new(Secret::new("SECRET-KEY-123")).with_endpoint(url);
        let text = model.generate("the system", "the prompt").await.unwrap();
        assert_eq!(text, r#"{"title":null}"#);

        let (head, body) = request.recv().unwrap();
        assert!(head.starts_with("POST /v1beta/models/m:generateContent HTTP/1.1"), "{head}");
        assert!(head.to_lowercase().contains("x-goog-api-key: secret-key-123"), "{head}");
        assert!(!head.lines().next().unwrap().contains("SECRET"), "the key is not in the URL");
        let body: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(
            body,
            json!({
                "systemInstruction": {"parts": [{"text": "the system"}]},
                "contents": [{"parts": [{"text": "the prompt"}]}],
                "generationConfig": {
                    "temperature": 0,
                    "maxOutputTokens": 512,
                    "responseMimeType": "application/json",
                    "thinkingConfig": {"thinkingBudget": 0},
                },
            })
        );
    }

    #[tokio::test]
    async fn gemini_text_errors_never_hold_the_key_or_the_body() {
        let (url, _) = serve_once("400 Bad Request", "", r#"{"error":"bad key SECRET-KEY-123"}"#.into());
        let error = GeminiText::new(Secret::new("SECRET-KEY-123")).with_endpoint(url).generate("s", "p").await.unwrap_err();
        assert_eq!(error.to_string(), "HTTP 400");

        let (url, _) = serve_once("429 Too Many Requests", "Retry-After: 17\r\n", "{}".into());
        let error = GeminiText::new(Secret::new("SECRET-KEY-123")).with_endpoint(url).generate("s", "p").await.unwrap_err();
        assert!(matches!(error, TextError::RateLimited { retry_after: Some(d) } if d == Duration::from_secs(17)));

        let (url, _) = serve_once("200 OK", "", "not json SECRET-KEY-123".into());
        let error = GeminiText::new(Secret::new("SECRET-KEY-123")).with_endpoint(url).generate("s", "p").await.unwrap_err();
        assert!(!error.to_string().contains("SECRET"), "{error}");

        // A closed port: the library error names the URL, which here holds the key.
        let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        let error = GeminiText::new(Secret::new("SECRET-KEY-123")).with_endpoint(format!("http://{closed}/?key=SECRET-KEY-123")).generate("s", "p").await.unwrap_err();
        assert!(!error.to_string().contains("SECRET"), "{error}");
    }
}
