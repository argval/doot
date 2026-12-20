//! Text translation behind a transcription provider: speech is transcribed live (Gemini
//! Transcribe Live), then the text goes to a text model. This avoids speech generation
//! for captions, but slow text requests or service quotas can still delay translation.
//! Finished lines emit `TranslationPending` immediately so later partials and drafts never
//! wait; `TranslationReady` resolves pending lines in FIFO order.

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
/// Bound concurrent final translation requests if a provider emits unusually many finals.
const MAX_TRANSLATIONS: usize = 32;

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

    fn send_delays(&self) -> crate::provider::SendDelays {
        self.inner.send_delays()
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

struct TranslationTask {
    source: String,
    task: JoinHandle<Result<String, TextError>>,
}

impl Drop for TranslationTask {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// Live open-utterance state. Resetting to `Default` aborts any in-flight draft and clears
/// shown text so stale drafts cannot leak into a later utterance or terminal flush.
#[derive(Default)]
struct OpenLine {
    source: String,
    drafted: String,
    shown: String,
    in_flight: Option<TranslationTask>,
}

impl OpenLine {
    /// Awaits the in-flight draft task. Call only when `in_flight.is_some()`.
    async fn finish_draft(&mut self) -> Result<String, TextError> {
        let Some(draft) = self.in_flight.as_mut() else { return std::future::pending().await };
        (&mut draft.task).await.unwrap_or_else(|e| Err(TextError::Failed(e.to_string())))
    }
}

/// Lifecycle of the inner event stream. Pending translations always flush before exit.
enum InputState {
    Open,
    Closed,
    Ending(ProviderEvent),
}

/// Translates one connection's events. Finals emit `TranslationPending` immediately and resolve
/// as `TranslationReady` in FIFO order, so later partials and drafts never block on slow finals.
/// Only one draft request runs at a time, for the newest text of the open line.
async fn run<M: TextModel>(mut input: mpsc::Receiver<ProviderEvent>, out: mpsc::Sender<ProviderEvent>, translator: Translator<M>) {
    let mut pending: VecDeque<TranslationTask> = VecDeque::new();
    let mut open = OpenLine::default();
    let mut drafts_paused = None::<Instant>;
    let mut warned = false;
    let mut input_state = InputState::Open;
    loop {
        let mut ready = Vec::new();
        tokio::select! {
            event = input.recv(), if matches!(input_state, InputState::Open) => match event {
                Some(ProviderEvent::Partial { source, .. }) => {
                    if source.is_empty() {
                        open = OpenLine::default();
                    } else if source != open.source {
                        open.source = source;
                        ready.push(ProviderEvent::Partial { source: open.source.clone(), translation: open.shown.clone() });
                    }
                }
                Some(ProviderEvent::Final { source, start, end, .. }) => {
                    open = OpenLine::default();
                    if pending.len() >= MAX_TRANSLATIONS {
                        ready.push(ProviderEvent::Final { source, translation: String::new(), start, end });
                        ready.push(ProviderEvent::Warning("Translation backlog is full; showing original speech".into()));
                    } else {
                        let task = translator.spawn(&source);
                        ready.push(ProviderEvent::TranslationPending { source: source.clone(), start, end });
                        pending.push_back(TranslationTask { source, task });
                    }
                }
                Some(event @ (ProviderEvent::Reconnect | ProviderEvent::Closed(_) | ProviderEvent::Failed(_))) => {
                    open = OpenLine::default();
                    input_state = InputState::Ending(event);
                }
                Some(other) => ready.push(other),
                None => {
                    open = OpenLine::default();
                    input_state = InputState::Closed;
                }
            },
            result = finished(&mut pending), if !pending.is_empty() => {
                let item = pending.pop_front().expect("guarded");
                let mut failure_warning = None;
                let translation = result.unwrap_or_else(|e| {
                    tracing::warn!("caption translation failed: {e}");
                    if !std::mem::replace(&mut warned, true) {
                        failure_warning = Some(ProviderEvent::Warning(format!("Translation failed ({e}); showing original speech")));
                    }
                    String::new()
                });
                if !translation.is_empty() {
                    translator.remember(&item.source, &translation);
                }
                ready.push(ProviderEvent::TranslationReady { translation });
                if let Some(warning) = failure_warning {
                    ready.push(warning);
                }
            }
            result = open.finish_draft(), if matches!(input_state, InputState::Open) && open.in_flight.is_some() => {
                let draft = open.in_flight.take().expect("guarded");
                match result {
                    Ok(translation) => {
                        if draft.source == open.source && !open.source.is_empty() && translation != open.shown {
                            open.shown = translation;
                            ready.push(ProviderEvent::Partial { source: open.source.clone(), translation: open.shown.clone() });
                        }
                    }
                    Err(TextError::RateLimited { retry_after }) => {
                        tracing::warn!("draft translation rate limited");
                        drafts_paused = Some(Instant::now() + retry_after.unwrap_or(DRAFT_PAUSE));
                    }
                    // ponytail: a failed draft is only logged; the finished line reports failures.
                    Err(e) => tracing::debug!("draft translation failed: {e}"),
                }
            }
            _ = out.closed() => return,
        }
        for event in ready {
            if out.send(event).await.is_err() {
                return;
            }
        }
        if matches!(input_state, InputState::Open) {
            let paused = drafts_paused.is_some_and(|until| Instant::now() < until);
            if open.in_flight.is_none() && !paused && !open.source.is_empty() && open.source != open.drafted {
                open.drafted = open.source.clone();
                open.in_flight = Some(TranslationTask { source: open.source.clone(), task: translator.spawn(&open.source) });
            }
        }
        if !matches!(input_state, InputState::Open) && pending.is_empty() {
            if let InputState::Ending(event) = input_state {
                let _ = out.send(event).await;
            }
            return;
        }
    }
}

/// The result of the oldest pending final translation.
async fn finished(pending: &mut VecDeque<TranslationTask>) -> Result<String, TextError> {
    let Some(item) = pending.front_mut() else { return std::future::pending().await };
    (&mut item.task).await.unwrap_or_else(|e| Err(TextError::Failed(e.to_string())))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::oneshot;

    struct ModelCall {
        prompt: String,
        reply: oneshot::Sender<Result<String, TextError>>,
    }

    /// Test model that hands each request to the test so completion order is explicit.
    #[derive(Clone)]
    struct Controlled {
        calls: mpsc::Sender<ModelCall>,
    }

    impl TextModel for Controlled {
        async fn generate(&self, _system: &str, prompt: &str, _search: bool) -> Result<String, TextError> {
            let (reply, rx) = oneshot::channel();
            self.calls.send(ModelCall { prompt: prompt.to_owned(), reply }).await.map_err(|_| TextError::Failed("closed".into()))?;
            let text = rx.await.map_err(|_| TextError::Failed("dropped".into()))??;
            Ok(serde_json::json!({ "translation": text }).to_string())
        }
    }

    fn start<M: TextModel>(model: M) -> (mpsc::Sender<ProviderEvent>, mpsc::Receiver<ProviderEvent>) {
        let translator = Translator { model: Arc::new(model), system: system_prompt("es", "en"), prompt: Arc::default(), recent: Arc::default() };
        let (input, rx) = mpsc::channel(64);
        let (tx, out) = mpsc::channel(64);
        tokio::spawn(run(rx, tx, translator));
        (input, out)
    }

    fn controlled() -> (mpsc::Sender<ProviderEvent>, mpsc::Receiver<ProviderEvent>, mpsc::Receiver<ModelCall>) {
        let (calls_tx, calls_rx) = mpsc::channel(64);
        let (input, out) = start(Controlled { calls: calls_tx });
        (input, out, calls_rx)
    }

    fn partial(source: &str) -> ProviderEvent {
        ProviderEvent::Partial { source: source.into(), translation: String::new() }
    }

    fn final_(source: &str) -> ProviderEvent {
        let now = Instant::now();
        ProviderEvent::Final { source: source.into(), translation: String::new(), start: now, end: now }
    }

    async fn next_event(out: &mut mpsc::Receiver<ProviderEvent>) -> ProviderEvent {
        timeout(Duration::from_secs(2), out.recv()).await.expect("event deadline").expect("event stream closed")
    }

    async fn next_call(calls: &mut mpsc::Receiver<ModelCall>) -> ModelCall {
        timeout(Duration::from_secs(2), calls.recv()).await.expect("model call deadline").expect("model calls closed")
    }

    #[tokio::test]
    async fn finished_lines_emit_pending_at_once_and_keep_fifo_when_later_returns_first() {
        let (input, mut out, mut calls) = controlled();
        input.send(final_("uno")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "uno"));
        let first = next_call(&mut calls).await;
        input.send(final_("dos")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "dos"));
        let second = next_call(&mut calls).await;
        // Both requests started before either answered, so the second had no context yet.
        assert!(!second.prompt.contains("Earlier lines"));
        second.reply.send(Ok("DOS".into())).unwrap();
        tokio::task::yield_now().await;
        assert!(out.try_recv().is_err(), "later translation must wait for earlier pending source");
        first.reply.send(Ok("UNO".into())).unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: "UNO".into() });
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: "DOS".into() });
        drop(input);
        assert_eq!(out.recv().await, None);
    }

    #[tokio::test]
    async fn slow_final_translation_never_blocks_new_partials_or_drafts() {
        let (input, mut out, mut calls) = controlled();
        input.send(final_("hola")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "hola"));
        let first_final = next_call(&mut calls).await;

        // While the earlier final is still in flight, new partials and drafts flow immediately.
        input.send(partial("qué tal")).await.unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::Partial { source: "qué tal".into(), translation: String::new() });
        let draft_call = next_call(&mut calls).await;
        assert!(draft_call.prompt.ends_with("Text:\nqué tal"));
        draft_call.reply.send(Ok("QUÉ TAL".into())).unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::Partial { source: "qué tal".into(), translation: "QUÉ TAL".into() });

        // Now complete the earlier final and confirm subsequent requests see it as context.
        first_final.reply.send(Ok("HOLA".into())).unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: "HOLA".into() });
        input.send(final_("qué tal?")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "qué tal?"));
        let second_final = next_call(&mut calls).await;
        assert!(second_final.prompt.contains("Earlier lines:\nhola => HOLA"));
        second_final.reply.send(Ok("QUÉ TAL?".into())).unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: "QUÉ TAL?".into() });
        drop(input);
        assert_eq!(out.recv().await, None);
    }

    #[tokio::test]
    async fn stale_drafts_are_discarded_or_aborted_and_terminal_flushes_pending_first() {
        let (input, mut out, mut calls) = controlled();
        // A draft whose source changed in flight is discarded and replaced by the latest source.
        input.send(partial("viejo")).await.unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::Partial { source: "viejo".into(), translation: String::new() });
        let superseded = next_call(&mut calls).await;
        input.send(partial("viejo cambiado")).await.unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::Partial { source: "viejo cambiado".into(), translation: String::new() });
        superseded.reply.send(Ok("OLD".into())).unwrap();
        let fresh = next_call(&mut calls).await;
        assert!(fresh.prompt.ends_with("Text:\nviejo cambiado"));
        assert!(out.try_recv().is_err(), "stale draft for superseded partial must not be emitted");

        // Finalizing aborts the in-flight draft and clears shown state; terminal flushes pending first.
        input.send(final_("viejo cambiado.")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "viejo cambiado."));
        let pending_final = next_call(&mut calls).await;
        assert!(fresh.reply.send(Ok("STALE FINAL".into())).is_err(), "in-flight draft must be aborted on Final");

        input.send(partial("nuevo")).await.unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::Partial { source: "nuevo".into(), translation: String::new() });
        let ending_draft = next_call(&mut calls).await;
        input.send(ProviderEvent::Reconnect).await.unwrap();
        tokio::task::yield_now().await;
        assert!(out.try_recv().is_err(), "Reconnect must wait for pending translations to flush");
        assert!(ending_draft.reply.send(Ok("STALE END".into())).is_err(), "draft must be aborted on terminal event");

        pending_final.reply.send(Ok("OLD CHANGED.".into())).unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: "OLD CHANGED.".into() });
        assert_eq!(next_event(&mut out).await, ProviderEvent::Reconnect);
        assert_eq!(out.recv().await, None);
    }

    #[tokio::test]
    async fn a_failed_translation_signals_empty_ready_warns_once_and_flushes_before_closed() {
        let (input, mut out, mut calls) = controlled();
        input.send(final_("uno")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "uno"));
        let first = next_call(&mut calls).await;
        input.send(final_("dos")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == "dos"));
        let second = next_call(&mut calls).await;
        input.send(ProviderEvent::Closed(Some("bye".into()))).await.unwrap();

        first.reply.send(Err(TextError::Failed("down".into()))).unwrap();
        second.reply.send(Err(TextError::Failed("down".into()))).unwrap();
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: String::new() });
        assert!(matches!(next_event(&mut out).await, ProviderEvent::Warning(w) if w.starts_with("Translation failed")));
        assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: String::new() });
        assert_eq!(next_event(&mut out).await, ProviderEvent::Closed(Some("bye".into())));
        assert_eq!(out.recv().await, None);
    }

    #[tokio::test]
    async fn backlog_cap_emits_untranslated_final_without_breaking_fifo() {
        let (input, mut out, mut calls) = controlled();
        let mut held = Vec::with_capacity(MAX_TRANSLATIONS);
        for i in 0..MAX_TRANSLATIONS {
            let text = format!("line-{i}");
            input.send(final_(&text)).await.unwrap();
            assert!(matches!(next_event(&mut out).await, ProviderEvent::TranslationPending { source, .. } if source == text));
            held.push(next_call(&mut calls).await);
        }

        // The next final exceeds MAX_TRANSLATIONS: it finishes untranslated without touching FIFO.
        input.send(final_("overflow")).await.unwrap();
        assert!(matches!(next_event(&mut out).await, ProviderEvent::Final { source, translation, .. } if source == "overflow" && translation.is_empty()));
        assert!(matches!(next_event(&mut out).await, ProviderEvent::Warning(w) if w.contains("backlog is full")));
        assert!(calls.try_recv().is_err(), "overflow must not spawn a new translation task");

        // Complete held translations in reverse order; outputs still arrive in FIFO order.
        for (i, call) in held.into_iter().enumerate().rev() {
            call.reply.send(Ok(format!("LINE-{i}"))).unwrap();
        }
        for i in 0..MAX_TRANSLATIONS {
            assert_eq!(next_event(&mut out).await, ProviderEvent::TranslationReady { translation: format!("LINE-{i}") });
        }
        drop(input);
        assert_eq!(out.recv().await, None);
    }

    #[test]
    fn replies_are_read_as_json_or_plain_text() {
        assert_eq!(parse("```json\n{\"translation\": \" Hi \"}\n```").as_deref(), Some("Hi"));
        assert_eq!(parse("Hi there").as_deref(), Some("Hi there"));
        assert_eq!(parse("{\"translation\": \"\"}"), None);
    }
}
