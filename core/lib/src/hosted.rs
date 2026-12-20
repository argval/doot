//! Hosted captions: the host app makes the text itself (Apple speech and
//! translation, file import), and the core gives it the same segment IDs,
//! caption events, and History rows as Gemini captions. No network, no runtime.

use crate::captions::Captions;
use crate::config::{EngineConfig, Secret};
use crate::event::{CaptionEvent, CaptionListener};
use crate::provider::ProviderEvent;
use crate::text::normalize;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

pub struct HostedEngine {
    state: Mutex<State>,
    listener: Arc<dyn CaptionListener>,
}

struct State {
    /// `None` after `stop`.
    captions: Option<Captions>,
    /// Events made but not yet given to the listener.
    queue: VecDeque<CaptionEvent>,
    /// A caller is giving the queue to the listener.
    delivering: bool,
}

impl HostedEngine {
    /// A target equal to the source means transcription only, as in `EngineConfig::new`.
    pub fn new(src_lang: &str, dst_lang: Option<String>, history_dir: Option<PathBuf>, listener: Arc<dyn CaptionListener>) -> Self {
        // No key: hosted captions call no service.
        let mut config = EngineConfig::new(src_lang, dst_lang, Secret::new(""));
        config.history_dir = history_dir;
        let state = State { captions: Some(Captions::new(&config)), queue: VecDeque::new(), delivering: false };
        Self { state: Mutex::new(state), listener }
    }

    /// Whole text of the open caption so far. An empty `translation` means none yet.
    pub fn partial(&self, source: &str, translation: &str) {
        let (source, translation) = (normalize(source), normalize(translation));
        if !source.is_empty() || !translation.is_empty() {
            self.run(|captions| captions.apply(ProviderEvent::Partial { source, translation }));
        }
    }

    /// Finishes the open caption. Times are audio positions in ms from the session start.
    pub fn finish(&self, source: &str, translation: &str, start_ms: u64, end_ms: u64) {
        self.run(|captions| captions.finish(normalize(source), normalize(translation), start_ms, end_ms.max(start_ms)));
    }

    pub fn translation_pending(&self, source: &str, start_ms: u64, end_ms: u64) {
        self.run(|captions| captions.translation_pending(normalize(source), start_ms, end_ms.max(start_ms)));
    }

    pub fn translation_ready(&self, translation: &str) {
        self.run(|captions| captions.translation_ready(normalize(translation)));
    }

    /// A sound cue such as "[applause]" at an audio position. The open caption continues.
    pub fn add_cue(&self, text: &str, at_ms: u64) {
        self.run(|captions| captions.cue(text, at_ms));
    }

    /// Closes History. Later calls are ignored. Events made before it are still delivered.
    pub fn stop(&self) {
        self.enqueue(|captions| captions.take().map(|mut c| c.finish_pending()).unwrap_or_default());
    }

    /// Makes events under the lock and queues them. One caller at a time gives the
    /// queue to the listener without the lock, so events keep call order and the
    /// listener may call back into the engine.
    fn run(&self, make: impl FnOnce(&mut Captions) -> Vec<CaptionEvent>) {
        self.enqueue(|captions| captions.as_mut().map(make).unwrap_or_default());
    }

    fn enqueue(&self, make: impl FnOnce(&mut Option<Captions>) -> Vec<CaptionEvent>) {
        {
            let Ok(mut guard) = self.state.lock() else { return };
            let state = &mut *guard;
            state.queue.extend(make(&mut state.captions));
            if std::mem::replace(&mut state.delivering, true) {
                return;
            }
        }
        loop {
            let event = {
                let Ok(mut state) = self.state.lock() else { return };
                match state.queue.pop_front() {
                    Some(event) => event,
                    None => {
                        state.delivering = false;
                        return;
                    }
                }
            };
            self.listener.on_event(event);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::history::{self, ExportFormat};
    use std::sync::Weak;
    use tokio::time::Instant;

    #[derive(Default)]
    struct Collect(Mutex<Vec<CaptionEvent>>);

    impl CaptionListener for Collect {
        fn on_event(&self, event: CaptionEvent) {
            self.0.lock().unwrap().push(event);
        }
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("doot-hosted-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir
    }

    #[test]
    fn hosted_captions_send_the_same_events_as_the_gemini_path() {
        for dst in [Some("en".to_owned()), None] {
            let mut gemini = Captions::new(&EngineConfig::new("es", dst.clone(), Secret::new("k")));
            let now = Instant::now();
            let expected: Vec<_> = [
                ProviderEvent::Partial { source: "Hola".into(), translation: String::new() },
                ProviderEvent::Partial { source: "Hola mundo".into(), translation: "Hello world".into() },
                ProviderEvent::Final { source: "Hola mundo.".into(), translation: "Hello world.".into(), start: now, end: now },
                ProviderEvent::Final { source: "ruido".into(), translation: String::new(), start: now, end: now },
            ]
            .into_iter()
            .flat_map(|e| gemini.apply(e))
            .collect();

            let collected = Arc::new(Collect::default());
            let hosted = HostedEngine::new("es", dst.clone(), None, collected.clone());
            hosted.partial(" Hola ", "");
            hosted.partial("", ""); // empty: ignored
            hosted.partial("Hola  mundo", "Hello world");
            hosted.finish("Hola mundo.", "Hello world.", 0, 1_000);
            hosted.finish("ruido", "", 1_000, 2_000);
            assert_eq!(*collected.0.lock().unwrap(), expected, "dst {dst:?}");
            assert!(expected.len() >= 4, "{expected:?}");
        }
    }

    #[test]
    fn pending_sources_do_not_block_new_speech_and_stop_preserves_untranslated_lines() {
        let dir = temp_dir("pending");
        let collected = Arc::new(Collect::default());
        let hosted = HostedEngine::new("es", Some("en".into()), Some(dir.clone()), collected.clone());
        hosted.partial("Uno", "A");
        hosted.translation_pending("Uno", 100, 700);
        hosted.partial("Dos", "");
        hosted.translation_pending("Dos", 800, 1200);
        hosted.translation_ready("One");
        hosted.stop();
        hosted.translation_ready("Too late");
        let events = collected.0.lock().unwrap();
        use crate::TranslationStatus::{Final, Unavailable};
        assert!(matches!(events.as_slice(), [
            CaptionEvent::SourcePartial { segment: 1, .. },
            CaptionEvent::Translation { segment: 1, revision: 1, .. },
            CaptionEvent::SourceFinal { segment: 1, .. },
            CaptionEvent::SourcePartial { segment: 2, .. },
            CaptionEvent::SourceFinal { segment: 2, .. },
            CaptionEvent::Translation { segment: 1, revision: 2, status: Final, .. },
            CaptionEvent::Translation { segment: 2, revision: 1, status: Unavailable, .. },
            CaptionEvent::Status { .. },
        ]), "{events:?}");
        let session = history::load(&dir, &history::list(&dir, "").unwrap()[0].id).unwrap();
        let rows: Vec<_> = session.segments.iter().map(|s| (s.source.as_str(), s.text.as_str(), s.start_ms)).collect();
        assert_eq!(rows, [("Uno", "One", 100), ("Dos", "", 800)]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn history_rows_carry_the_given_times_and_load_in_start_order() {
        let dir = temp_dir("times");
        let hosted = HostedEngine::new("es", Some("en".into()), Some(dir.clone()), Arc::new(Collect::default()));
        hosted.partial("Hola", "Hello");
        hosted.add_cue("[applause]", 61_500);
        hosted.finish("Hola.", "Hello.", 61_000, 63_250);
        hosted.stop();
        hosted.stop();
        let session = history::load(&dir, &history::list(&dir, "").unwrap()[0].id).unwrap();
        let rows: Vec<_> = session.segments.iter().map(|s| (s.source.as_str(), s.text.as_str(), s.start_ms, s.end_ms)).collect();
        assert_eq!(rows, [("Hola.", "Hello.", 61_000, 63_250), ("", "[applause]", 61_500, 61_500)]);
        assert!(history::export(&session, ExportFormat::Vtt).ends_with("00:01:01.500 --> 00:01:02.500\n[applause]\n"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn calls_after_stop_are_ignored() {
        let collected = Arc::new(Collect::default());
        let hosted = HostedEngine::new("en", None, None, collected.clone());
        hosted.partial("Hi", "");
        hosted.stop();
        hosted.partial("Hi there", "");
        hosted.finish("Hi there.", "", 0, 1);
        hosted.add_cue("[music]", 0);
        assert_eq!(*collected.0.lock().unwrap(), [CaptionEvent::SourcePartial { segment: 1, committed: String::new(), tentative: "Hi".into() }]);
    }

    /// Calls back into the engine from `on_event`: a partial, then `stop`.
    struct Reentrant {
        engine: Mutex<Weak<HostedEngine>>,
        seen: Mutex<Vec<CaptionEvent>>,
    }

    impl CaptionListener for Reentrant {
        fn on_event(&self, event: CaptionEvent) {
            let count = {
                let mut seen = self.seen.lock().unwrap();
                seen.push(event);
                seen.len()
            };
            if let Some(engine) = self.engine.lock().unwrap().upgrade() {
                match count {
                    1 => engine.partial("Hi there", ""),
                    2 => engine.stop(),
                    _ => {}
                }
            }
        }
    }

    #[test]
    fn a_listener_may_call_back_and_stop_inside_on_event() {
        let listener = Arc::new(Reentrant { engine: Mutex::new(Weak::new()), seen: Mutex::new(Vec::new()) });
        let hosted = Arc::new(HostedEngine::new("en", None, None, listener.clone()));
        *listener.engine.lock().unwrap() = Arc::downgrade(&hosted);
        hosted.partial("Hi", "");
        hosted.finish("Hi there.", "", 0, 1);
        let expected = [
            CaptionEvent::SourcePartial { segment: 1, committed: String::new(), tentative: "Hi".into() },
            CaptionEvent::SourcePartial { segment: 1, committed: "Hi".into(), tentative: " there".into() },
        ];
        assert_eq!(*listener.seen.lock().unwrap(), expected, "the nested call is delivered after the event that made it; then stop ends the session");
    }
}
