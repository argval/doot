//! Turns provider events into the UI's caption events: assigns segment IDs and
//! translation revisions, and saves finished captions to History.

use crate::config::EngineConfig;
use crate::event::{CaptionEvent, TranslationStatus};
use crate::history::{HistorySegment, HistoryWriter};
use crate::provider::ProviderEvent;
use crate::text::normalize;
use tokio::time::Instant;

/// Status for a line that ended with source text only. The app clears it at the next translated line.
pub const UNTRANSLATED: &str = "The last line was not translated. It shows the original speech.";
/// Longest sound cue kept. Cues are short labels such as "[applause]".
pub const CUE_MAX_CHARS: usize = 40;

struct Open {
    id: u64,
    source: String,
    translation: String,
    revision: u32,
    start_ms: u64,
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
        let start_ms = self.started.elapsed().as_millis() as u64;
        self.open.get_or_insert_with(|| {
            *last_id += 1;
            Open { id: *last_id, source: String::new(), translation: String::new(), revision: 0, start_ms }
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
                let (start_ms, end_ms) = (self.ms(start), self.ms(end));
                out = self.finish(source, translation, start_ms, end_ms);
            }
            ProviderEvent::Warning(message) => out.push(CaptionEvent::Status { message }),
            // The engine handles the end of a connection.
            ProviderEvent::Reconnect | ProviderEvent::Closed(_) => {}
        }
        out
    }

    /// Finishes the open caption (or a new one) and saves it. Times are audio
    /// positions in ms from the session start.
    pub fn finish(&mut self, source: String, translation: String, start_ms: u64, end_ms: u64) -> Vec<CaptionEvent> {
        let open = self.open();
        let (segment, revision) = (open.id, open.revision + 1);
        self.open = None;
        self.close(segment, revision, source, translation, start_ms, end_ms)
    }

    /// Finishes and saves a caption the provider left open, with the text it showed.
    /// For a provider that ended without a Final, such as one that Stop gave up on.
    pub fn finish_open(&mut self) -> Vec<CaptionEvent> {
        let Some(open) = self.open.take().filter(|o| !o.source.is_empty() || !o.translation.is_empty()) else {
            return Vec::new();
        };
        let end_ms = self.ms(Instant::now());
        self.close(open.id, open.revision + 1, open.source, open.translation, open.start_ms, end_ms)
    }

    /// A sound cue such as "[applause]": a finished segment with a new ID, shown in
    /// the main caption slot. The open caption keeps its ID and continues.
    pub fn cue(&mut self, text: &str, at_ms: u64) -> Vec<CaptionEvent> {
        let text: String = normalize(text).chars().take(CUE_MAX_CHARS).collect();
        let text = text.trim_end().to_owned();
        if text.is_empty() {
            return Vec::new();
        }
        // The app drops a new segment with an ID below one it has shown, so an open
        // caption that showed nothing yet takes a new ID after the cue.
        if self.open.as_ref().is_some_and(|o| o.source.is_empty() && o.translation.is_empty()) {
            self.open = None;
        }
        self.last_id += 1;
        let (source, translation) = if self.translating { (String::new(), text) } else { (text, String::new()) };
        self.close(self.last_id, 1, source, translation, at_ms, at_ms)
    }

    /// Sends the final events of a segment and appends it to History.
    fn close(&mut self, segment: u64, revision: u32, source: String, translation: String, start_ms: u64, end_ms: u64) -> Vec<CaptionEvent> {
        let mut out = vec![CaptionEvent::SourceFinal { segment, text: source.clone() }];
        let saved = if !self.translating {
            HistorySegment { source: String::new(), text: source, start_ms, end_ms }
        } else {
            if translation.is_empty() {
                tracing::warn!(segment, "a line finished without a translation");
                out.push(CaptionEvent::Status { message: UNTRANSLATED.into() });
            } else {
                let committed = translation.clone();
                out.push(CaptionEvent::Translation { segment, committed, tentative: String::new(), status: TranslationStatus::Final, revision });
            }
            HistorySegment { source, text: translation, start_ms, end_ms }
        };
        if let Some(writer) = self.history.as_mut().filter(|_| !saved.text.is_empty() || !saved.source.is_empty())
            && let Err(e) = writer.append(&saved)
        {
            // Report once and stop: a full disk would fail on every caption.
            self.history = None;
            out.push(CaptionEvent::Error { message: format!("Could not save this session to History: {e}") });
        }
        out
    }

    /// Audio time from the start of the session.
    pub fn ms(&self, at: Instant) -> u64 {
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

    #[test]
    fn a_cue_is_its_own_segment_and_the_open_caption_continues() {
        use TranslationStatus::{Final, Tentative};
        let mut captions = Captions::new(&EngineConfig::new("es", Some("en".into()), Secret::new("k")));
        captions.apply(partial("Hola", "Hello"));
        assert_eq!(
            captions.cue("  [applause] ", 500),
            vec![CaptionEvent::SourceFinal { segment: 2, text: String::new() }, translation(2, "[applause]", Final, 1)],
            "with translation on, the cue is a final translated line"
        );
        assert!(captions.cue(" \n ", 600).is_empty(), "a blank cue is ignored");
        assert_eq!(captions.cue(&"x".repeat(100), 700).len(), 2);
        assert_eq!(captions.apply(partial("Hola mundo", "")), vec![CaptionEvent::SourcePartial { segment: 1, text: "Hola mundo".into() }]);
        assert_eq!(captions.apply(partial("", "Hello world")), vec![translation(1, "Hello world", Tentative, 2)]);
        assert_eq!(captions.apply(done("Hola mundo.", "Hello world.")), vec![CaptionEvent::SourceFinal { segment: 1, text: "Hola mundo.".into() }, translation(1, "Hello world.", Final, 3)]);
        assert_eq!(captions.apply(partial("Adiós", "")), vec![CaptionEvent::SourcePartial { segment: 4, text: "Adiós".into() }], "IDs keep growing after cues");

        let mut plain = Captions::new(&EngineConfig::new("en", None, Secret::new("k")));
        plain.apply(partial("", "not shown")); // opens a caption that shows nothing
        assert_eq!(plain.cue("[music]", 0), vec![CaptionEvent::SourceFinal { segment: 2, text: "[music]".into() }], "with translation off, a final source line");
        assert_eq!(plain.apply(partial("Hi", "")), vec![CaptionEvent::SourcePartial { segment: 3, text: "Hi".into() }], "a caption that showed nothing gets an ID above the cue");
        let long = plain.cue(&format!("{} y", "x".repeat(CUE_MAX_CHARS - 1)), 0);
        assert_eq!(long, vec![CaptionEvent::SourceFinal { segment: 4, text: "x".repeat(CUE_MAX_CHARS - 1) }], "cut to the limit without a trailing space");
    }
}
