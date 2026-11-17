//! Text translation behind a transcription provider: speech is transcribed live (Gemini
//! Transcribe Live), then the text goes to a text model. This avoids speech generation
//! for captions, but slow text requests or service quotas can still delay translation.
//! The open line gets a draft translation; each finished line is translated once, in order.

use crate::context::{TextError, TextModel, strip_fence};
use crate::provider::{ProviderConnection, ProviderError, ProviderEvent, SpeechProvider};
use serde_json::Value;
use std::collections::VecDeque;
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::{Instant, timeout};

/// Longest wait for one translation. A finished line that takes longer is shown untranslated.
const TRANSLATE_TIMEOUT: Duration = Duration::from_secs(3);
/// Finished lines (with their translations) sent as context with each request.
const CONTEXT_LINES: usize = 2;
/// How long drafts stop after a rate limit without `Retry-After`.
const DRAFT_PAUSE: Duration = Duration::from_secs(5);

/// A transcription provider whose lines are translated by a text model.
pub struct Cascade<P, M> {
    inner: P,
    translator: Translator<M>,
}

impl<P: SpeechProvider, M: TextModel> Cascade<P, M> {
    /// `inner` must transcribe only (no target). `prompt` is the first spelling prompt (hint and glossary).
    pub fn new(inner: P, model: M, source: &str, target: &str, prompt: String) -> Self {
        let translator = Translator {
            model: Arc::new(model),
            system: system_prompt(source, target),
            prompt: Arc::new(Mutex::new(prompt)),
            recent: Arc::default(),
        };
        Self { inner, translator }
    }
}

impl<P: SpeechProvider, M: TextModel> SpeechProvider for Cascade<P, M> {
    async fn connect(&self) -> Result<ProviderConnection, ProviderError> {
        let inner = self.inner.connect().await?;
        let (tx, events) = mpsc::channel(32);
        tokio::spawn(run(inner.events, tx, self.translator.clone()));
        Ok(ProviderConnection { audio: inner.audio, events })
    }

    fn sent_samples(&self) -> Arc<AtomicU64> {
        self.inner.sent_samples()
    }

    /// The prompt holds the hint and the learned names, so translations spell them the same way.
    fn set_prompt(&self, prompt: String) {
        *lock(&self.translator.prompt) = prompt.clone();
        self.inner.set_prompt(prompt);
    }

    fn set_terms(&self, terms: Vec<String>) {
        self.inner.set_terms(terms);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

fn system_prompt(source: &str, target: &str) -> String {
    let from = if source == "auto" { "the spoken language".to_owned() } else { format!("language \"{source}\"") };
    format!(
        "You translate live speech captions from {from} into language \"{target}\". Reply with JSON only: {{\"translation\": \"...\"}}. \
         Translate only the text after \"Text:\", faithfully and naturally, and keep names as spelled. The text can stop in the middle \
         of a sentence: translate what is there and do not finish it. Earlier lines are context only; do not translate them again."
    )
}

/// Builds requests and keeps the context shared by all connections of one engine.
struct Translator<M> {
    model: Arc<M>,
    system: String,
    /// The speech prompt: hint, glossary, and learned names. Empty = none.
    prompt: Arc<Mutex<String>>,
    /// The last finished lines and their translations, oldest first.
    recent: Arc<Mutex<VecDeque<(String, String)>>>,
}

impl<M> Clone for Translator<M> {
    fn clone(&self) -> Self {
        Self { model: self.model.clone(), system: self.system.clone(), prompt: self.prompt.clone(), recent: self.recent.clone() }
    }
}

impl<M: TextModel> Translator<M> {
    /// Starts one request for `text`, with the names and the recent lines as context.
    fn spawn(&self, text: &str) -> JoinHandle<Result<String, TextError>> {
        let names = lock(&self.prompt).clone();
        let earlier: Vec<String> = lock(&self.recent).iter().map(|(source, translation)| format!("{source} => {translation}")).collect();
        let mut prompt = String::new();
        if !names.is_empty() {
            prompt.push_str(&format!("{names}\n\n"));
        }
        if !earlier.is_empty() {
            prompt.push_str(&format!("Earlier lines:\n{}\n\n", earlier.join("\n")));
        }
        prompt.push_str(&format!("Text:\n{text}"));
        let (model, system) = (self.model.clone(), self.system.clone());
        tokio::spawn(async move {
            let reply = timeout(TRANSLATE_TIMEOUT, model.generate(&system, &prompt, false))
                .await
                .map_err(|_| TextError::Failed(format!("no answer within {} s", TRANSLATE_TIMEOUT.as_secs())))??;
            parse(&reply).ok_or_else(|| TextError::Failed("the reply had no translation".into()))
        })
    }

    fn remember(&self, source: &str, translation: &str) {
        let mut recent = lock(&self.recent);
        recent.push_back((source.to_owned(), translation.to_owned()));
        while recent.len() > CONTEXT_LINES {
            recent.pop_front();
        }
    }
}

/// `{"translation": "..."}`; a bare text reply is taken as it is.
fn parse(reply: &str) -> Option<String> {
    let text = strip_fence(reply);
    let text = match serde_json::from_str::<Value>(text) {
        Ok(value) => value["translation"].as_str()?.trim().to_owned(),
        Err(_) => text.to_owned(),
    };
    (!text.is_empty()).then_some(text)
}

enum Queued {
    Ready(ProviderEvent),
    Final { source: String, start: Instant, end: Instant, task: JoinHandle<Result<String, TextError>> },
}

/// Translates one connection's events. Events leave in the order they came: a finished line
/// waits for its translation, and later events wait behind it, so caption segments stay correct.
/// Only one draft request runs at a time, for the newest text of the open line.
async fn run<M: TextModel>(mut input: mpsc::Receiver<ProviderEvent>, out: mpsc::Sender<ProviderEvent>, translator: Translator<M>) {
    let mut queue: VecDeque<Queued> = VecDeque::new();
    // The open line: its newest text, the text being drafted (with its request), and the last draft.
    let mut open = String::new();
    let mut draft: Option<(String, JoinHandle<Result<String, TextError>>)> = None;
    let (mut drafted, mut shown) = (String::new(), String::new());
    let mut drafts_paused = None::<Instant>;
    let mut warned = false;
    let mut input_open = true;
    loop {
        let mut ready = Vec::new();
        tokio::select! {
            event = input.recv(), if input_open => match event {
                Some(ProviderEvent::Partial { source, .. }) => {
                    if queue.is_empty() && source != open {
                        ready.push(ProviderEvent::Partial { source: source.clone(), translation: shown.clone() });
                    }
                    open = source;
                }
                Some(ProviderEvent::Final { source, start, end, .. }) => {
                    if let Some((_, task)) = draft.take() {
                        task.abort();
                    }
                    (open, drafted, shown) = Default::default();
                    let task = translator.spawn(&source);
                    queue.push_back(Queued::Final { source, start, end, task });
                }
                Some(other) => queue.push_back(Queued::Ready(other)),
                None => input_open = false,
            },
            result = finished(&mut queue), if matches!(queue.front(), Some(Queued::Final { .. })) => {
                let Some(Queued::Final { source, start, end, .. }) = queue.pop_front() else { unreachable!() };
                let translation = result.unwrap_or_else(|e| {
                    tracing::warn!("caption translation failed: {e}");
                    if !std::mem::replace(&mut warned, true) {
                        ready.push(ProviderEvent::Warning(format!("Translation failed ({e}); showing original speech")));
                    }
                    String::new()
                });
                if !translation.is_empty() {
                    translator.remember(&source, &translation);
                }
                ready.insert(0, ProviderEvent::Final { source, translation, start, end });
                // The open line waited behind this one; show it now.
                if queue.is_empty() && !open.is_empty() {
                    ready.push(ProviderEvent::Partial { source: open.clone(), translation: shown.clone() });
                }
            }
            result = async { (&mut draft.as_mut().expect("guarded").1).await }, if draft.is_some() => {
                let (text, _) = draft.take().expect("guarded");
                match result.unwrap_or_else(|e| Err(TextError::Failed(e.to_string()))) {
                    Ok(translation) => {
                        shown = translation;
                        if queue.is_empty() && !open.is_empty() {
                            ready.push(ProviderEvent::Partial { source: open.clone(), translation: shown.clone() });
                        }
                    }
                    Err(TextError::RateLimited { retry_after }) => {
                        tracing::warn!("draft translation rate limited");
                        drafts_paused = Some(Instant::now() + retry_after.unwrap_or(DRAFT_PAUSE));
                    }
                    // ponytail: a failed draft is only logged; the finished line reports failures.
                    Err(e) => tracing::debug!(draft = %text, "draft translation failed: {e}"),
                }
            }
        }
        while let Some(Queued::Ready(_)) = queue.front() {
            let Some(Queued::Ready(event)) = queue.pop_front() else { unreachable!() };
            ready.push(event);
        }
        for event in ready {
            let terminal = matches!(event, ProviderEvent::Reconnect | ProviderEvent::Closed(_) | ProviderEvent::Failed(_));
            if out.send(event).await.is_err() || terminal {
                return abort_all(queue, draft);
            }
        }
        let paused = drafts_paused.is_some_and(|until| Instant::now() < until);
        if draft.is_none() && queue.is_empty() && !paused && !open.is_empty() && open != drafted {
            drafted = open.clone();
            draft = Some((open.clone(), translator.spawn(&open)));
        }
        if !input_open && queue.is_empty() {
            return abort_all(queue, draft);
        }
    }
}

/// The result of the translation at the front of the queue (a `Final`).
async fn finished(queue: &mut VecDeque<Queued>) -> Result<String, TextError> {
    let Some(Queued::Final { task, .. }) = queue.front_mut() else { return std::future::pending().await };
    task.await.unwrap_or_else(|e| Err(TextError::Failed(e.to_string())))
}

fn abort_all(queue: VecDeque<Queued>, draft: Option<(String, JoinHandle<Result<String, TextError>>)>) {
    for item in queue {
        if let Queued::Final { task, .. } = item {
            task.abort();
        }
    }
    if let Some((_, task)) = draft {
        task.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Translates "Text:\n<x>" to "<X>" (upper case) after the next delay in its list.
    #[derive(Clone, Default)]
    struct Upper {
        delays: Arc<Mutex<VecDeque<Duration>>>,
        prompts: Arc<Mutex<Vec<String>>>,
        fail: bool,
    }

    impl TextModel for Upper {
        async fn generate(&self, _system: &str, prompt: &str, _search: bool) -> Result<String, TextError> {
            lock(&self.prompts).push(prompt.to_owned());
            let delay = lock(&self.delays).pop_front().unwrap_or_default();
            tokio::time::sleep(delay).await;
            if self.fail {
                return Err(TextError::Failed("down".into()));
            }
            let text = prompt.rsplit("Text:\n").next().unwrap_or_default();
            Ok(serde_json::json!({ "translation": text.to_uppercase() }).to_string())
        }
    }

    fn start(model: Upper) -> (mpsc::Sender<ProviderEvent>, mpsc::Receiver<ProviderEvent>) {
        let translator = Translator { model: Arc::new(model), system: system_prompt("es", "en"), prompt: Arc::default(), recent: Arc::default() };
        let (input, rx) = mpsc::channel(32);
        let (tx, out) = mpsc::channel(32);
        tokio::spawn(run(rx, tx, translator));
        (input, out)
    }

    fn partial(source: &str) -> ProviderEvent {
        ProviderEvent::Partial { source: source.into(), translation: String::new() }
    }

    fn final_(source: &str) -> ProviderEvent {
        let now = Instant::now();
        ProviderEvent::Final { source: source.into(), translation: String::new(), start: now, end: now }
    }

    async fn collect(mut out: mpsc::Receiver<ProviderEvent>) -> Vec<(String, String, bool)> {
        let mut seen = Vec::new();
        while let Some(event) = out.recv().await {
            match event {
                ProviderEvent::Partial { source, translation } => seen.push((source, translation, false)),
                ProviderEvent::Final { source, translation, .. } => seen.push((source, translation, true)),
                ProviderEvent::Warning(message) => seen.push((message, String::new(), false)),
                other => seen.push((format!("{other:?}"), String::new(), false)),
            }
        }
        seen
    }

    #[tokio::test]
    async fn finished_lines_keep_their_order_when_a_later_translation_returns_first() {
        let model = Upper { delays: Arc::new(Mutex::new([Duration::from_millis(80), Duration::ZERO].into())), ..Upper::default() };
        let (input, out) = start(model.clone());
        input.send(final_("uno")).await.unwrap();
        input.send(final_("dos")).await.unwrap();
        drop(input);
        let seen = collect(out).await;
        assert_eq!(seen, [("uno".into(), "UNO".into(), true), ("dos".into(), "DOS".into(), true)]);
        // Both requests started before either answered, so the second had no context yet.
        assert!(!lock(&model.prompts)[1].contains("Earlier lines"));
    }

    #[tokio::test]
    async fn the_open_line_shows_at_once_then_gets_a_draft_and_waits_behind_a_finished_line() {
        let model = Upper { delays: Arc::new(Mutex::new([Duration::from_millis(50)].into())), ..Upper::default() };
        let (input, out) = start(model.clone());
        input.send(final_("hola")).await.unwrap();
        input.send(partial("qué tal")).await.unwrap();
        tokio::time::sleep(Duration::from_millis(150)).await;
        drop(input);
        let seen = collect(out).await;
        assert_eq!(seen[0], ("hola".into(), "HOLA".into(), true));
        assert_eq!(seen[1], ("qué tal".into(), String::new(), false));
        assert_eq!(seen[2], ("qué tal".into(), "QUÉ TAL".into(), false));
        assert!(lock(&model.prompts)[1].contains("Earlier lines:\nhola => HOLA"));
    }

    #[tokio::test]
    async fn a_failed_translation_shows_the_source_and_warns_once() {
        let (input, out) = start(Upper { fail: true, ..Upper::default() });
        input.send(final_("uno")).await.unwrap();
        input.send(final_("dos")).await.unwrap();
        input.send(ProviderEvent::Closed(Some("bye".into()))).await.unwrap();
        let seen = collect(out).await;
        assert_eq!(seen.len(), 4, "{seen:?}");
        assert_eq!((seen[0].1.as_str(), seen[0].2), ("", true));
        assert!(seen[1].0.starts_with("Translation failed"));
        assert_eq!((seen[2].0.as_str(), seen[2].2), ("dos", true));
        assert!(seen[3].0.starts_with("Closed"));
    }

    #[test]
    fn replies_are_read_as_json_or_plain_text() {
        assert_eq!(parse("```json\n{\"translation\": \" Hi \"}\n```").as_deref(), Some("Hi"));
        assert_eq!(parse("Hi there").as_deref(), Some("Hi there"));
        assert_eq!(parse("{\"translation\": \"\"}"), None);
    }
}
