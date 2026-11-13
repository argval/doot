//! Turns provider events into the UI's caption events: assigns segment IDs and
//! translation revisions, and saves finished captions to History.

use crate::config::EngineConfig;
use crate::event::{CaptionEvent, TranslationStatus};
use crate::history::{HistorySegment, HistoryWriter};
use crate::provider::ProviderEvent;
use tokio::time::Instant;

/// Status for a line that ended with source text only. The app clears it at the next translated line.
pub const UNTRANSLATED: &str = "Gemini did not translate the last line. It shows the original speech.";

struct Open {
    id: u64,
    source: String,
    translation: String,
    revision: u32,
}

pub struct Captions {
    translating: bool,
    started: Instant,
    last_id: u64,
    open: Option<Open>,
    history: Option<HistoryWriter>,
}

impl Captions {
    pub fn new(config: &EngineConfig) -> Self {
        let history = config.history_dir.clone().map(|dir| HistoryWriter::new(dir, &config.src_lang, config.dst_lang.as_deref()));
        Self { translating: config.dst_lang.is_some(), started: Instant::now(), last_id: 0, open: None, history }
    }

    /// The open segment. The first text of an utterance opens a new one.
    fn open(&mut self) -> &mut Open {
        let last_id = &mut self.last_id;
        self.open.get_or_insert_with(|| {
            *last_id += 1;
            Open { id: *last_id, source: String::new(), translation: String::new(), revision: 0 }
        })
    }

    pub fn apply(&mut self, event: ProviderEvent) -> Vec<CaptionEvent> {
        let mut out = Vec::new();
        match event {
            ProviderEvent::Partial { source, translation } => {
                let translating = self.translating;
                let open = self.open();
                if !source.is_empty() && source != open.source {
                    open.source.clone_from(&source);
                    out.push(CaptionEvent::SourcePartial { segment: open.id, text: source });
                }
                if translating && !translation.is_empty() && translation != open.translation {
                    open.translation.clone_from(&translation);
                    open.revision += 1;
                    out.push(CaptionEvent::Translation {
                        segment: open.id,
                        committed: String::new(),
                        tentative: translation,
                        status: TranslationStatus::Tentative,
                        revision: open.revision,
                    });
                }
            }
            ProviderEvent::Final { source, translation, start, end } => {
                let open = self.open();
                let (segment, revision) = (open.id, open.revision + 1);
                self.open = None;
                out.push(CaptionEvent::SourceFinal { segment, text: source.clone() });
                let saved = if !self.translating {
                    HistorySegment { source: String::new(), text: source, start_ms: self.ms(start), end_ms: self.ms(end) }
                } else {
                    if translation.is_empty() {
                        tracing::warn!(segment, "the speech service finished a line without a translation");
                        out.push(CaptionEvent::Status { message: UNTRANSLATED.into() });
                    } else {
                        let committed = translation.clone();
                        out.push(CaptionEvent::Translation { segment, committed, tentative: String::new(), status: TranslationStatus::Final, revision });
                    }
                    HistorySegment { source, text: translation, start_ms: self.ms(start), end_ms: self.ms(end) }
                };
                if let Some(writer) = self.history.as_mut().filter(|_| !saved.text.is_empty() || !saved.source.is_empty())
                    && let Err(e) = writer.append(&saved)
                {
                    // Report once and stop: a full disk would fail on every caption.
                    self.history = None;
                    out.push(CaptionEvent::Error { message: format!("Could not save this session to History: {e}") });
                }
            }
            ProviderEvent::Warning(message) => out.push(CaptionEvent::Status { message }),
            // The engine handles the end of a connection.
            ProviderEvent::Reconnect | ProviderEvent::Closed(_) => {}
        }
        out
    }

    /// Audio time from the start of the session.
    fn ms(&self, at: Instant) -> u64 {
        at.saturating_duration_since(self.started).as_millis() as u64
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Secret;
    use std::time::Duration;

    fn partial(source: &str, translation: &str) -> ProviderEvent {
        ProviderEvent::Partial { source: source.into(), translation: translation.into() }
    }

    fn done(source: &str, translation: &str) -> ProviderEvent {
        let now = Instant::now();
        ProviderEvent::Final { source: source.into(), translation: translation.into(), start: now, end: now + Duration::from_secs(1) }
    }

    fn translation(segment: u64, text: &str, status: TranslationStatus, revision: u32) -> CaptionEvent {
        let (committed, tentative) = if status == TranslationStatus::Final { (text, "") } else { ("", text) };
        CaptionEvent::Translation { segment, committed: committed.into(), tentative: tentative.into(), status, revision }
    }

    #[test]
    fn segments_get_ids_and_translations_get_growing_revisions() {
        let mut captions = Captions::new(&EngineConfig::new("es", Some("en".into()), Secret::new("k")));
        use TranslationStatus::{Final, Tentative};
        assert_eq!(captions.apply(partial("", "Hello")), vec![translation(1, "Hello", Tentative, 1)], "a translation can come first");
        assert_eq!(
            captions.apply(partial("Hola mundo", "Hello world")),
            vec![CaptionEvent::SourcePartial { segment: 1, text: "Hola mundo".into() }, translation(1, "Hello world", Tentative, 2)]
        );
        assert!(captions.apply(partial("Hola mundo", "Hello world")).is_empty(), "unchanged text is not sent again");
        assert_eq!(
            captions.apply(done("Hola mundo.", "Hello world.")),
            vec![CaptionEvent::SourceFinal { segment: 1, text: "Hola mundo.".into() }, translation(1, "Hello world.", Final, 3)],
            "the source final comes before the final translation"
        );
        // A final without a partial still gets its own segment; a missing translation is a status, not an error.
        assert_eq!(
            captions.apply(done("ruido", "")),
            vec![CaptionEvent::SourceFinal { segment: 2, text: "ruido".into() }, CaptionEvent::Status { message: UNTRANSLATED.into() }]
        );
        assert_eq!(captions.apply(ProviderEvent::Warning("slow".into())), vec![CaptionEvent::Status { message: "slow".into() }]);
    }

    #[test]
    fn transcription_only_sends_no_translation() {
        let mut captions = Captions::new(&EngineConfig::new("en", None, Secret::new("k")));
        assert_eq!(captions.apply(partial("Hello", "ignored")), vec![CaptionEvent::SourcePartial { segment: 1, text: "Hello".into() }]);
        assert_eq!(captions.apply(done("Hello.", "")), vec![CaptionEvent::SourceFinal { segment: 1, text: "Hello.".into() }]);
    }
}
