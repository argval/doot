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
    pub fn new(src_lang: &str, dst_lang: Option<String>, history_dir: Option<PathBuf>, speaker_labels: bool, listener: Arc<dyn CaptionListener>) -> Self {
        // No key: hosted captions call no service.
        let mut config = EngineConfig::new(src_lang, dst_lang, Secret::new(""));
        config.history_dir = history_dir;
        let mut captions = Captions::new(&config);
        if speaker_labels {
            captions.enable_hosted_speakers();
        }
        let state = State { captions: Some(captions), queue: VecDeque::new(), delivering: false };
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

    pub fn add_speaker(&self, speaker: u8, start_ms: u64, end_ms: u64) {
        self.run(|captions| {
            captions.add_speaker(speaker, start_ms, end_ms);
            Vec::new()
        });
    }

    pub fn speakers_covered(&self, through_ms: u64) {
        self.run(|captions| captions.speakers_covered(through_ms, captions.ms(tokio::time::Instant::now())));
    }

    pub fn speaker_detection_stopped(&self) {
        self.run(Captions::stop_speakers);
    }

    /// A sound cue such as "[applause]" at an audio position. The open caption continues.
    pub fn add_cue(&self, text: &str, at_ms: u64) {
        self.run(|captions| captions.cue(text, at_ms));
    }

    /// Closes History. Later calls are ignored. Events made before it are still delivered.
    pub fn stop(&self) {
        self.enqueue(|captions| {
            let Some(mut captions) = captions.take() else { return Vec::new() };
            let mut out = captions.finish_pending();
            out.extend(captions.settle_all());
            out
        });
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
            let hosted = HostedEngine::new("es", dst.clone(), None, false, collected.clone());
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
        let hosted = HostedEngine::new("es", Some("en".into()), Some(dir.clone()), false, collected.clone());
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
        let hosted = HostedEngine::new("es", Some("en".into()), Some(dir.clone()), false, Arc::new(Collect::default()));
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
    fn hosted_speakers_share_the_audio_clock_and_flush_on_failure_or_stop() {
        for failure in [true, false] {
            let collected = Arc::new(Collect::default());
            let dir = temp_dir(if failure { "failure" } else { "stop" });
            let engine = HostedEngine::new("es", Some("en".into()), Some(dir.clone()), true, collected.clone());
            engine.finish("¿Listo? Sí.", "Ready? Yes.", 50_000, 51_200);
            engine.add_speaker(2, 51_000, 51_200);
            engine.add_speaker(1, 50_000, 51_000);
            engine.speakers_covered(51_200);
            engine.finish("Dos", "Two", 52_000, 53_000);
            engine.add_speaker(1, 52_000, 53_000);
            engine.add_speaker(2, 52_200, 52_500);
            if failure {
                engine.speaker_detection_stopped();
                engine.finish("Tres", "Three", 53_000, 54_000);
                assert!(matches!(collected.0.lock().unwrap().last(), Some(CaptionEvent::Translation { segment: 3, .. })));
            }
            engine.stop();
            let saved = history::load(&dir, &history::list(&dir, "").unwrap()[0].id).unwrap().segments;
            let events = collected.0.lock().unwrap();
            let shown: Vec<_> = events.iter().filter_map(|e| match e {
                CaptionEvent::SpeakerLayout { parts, .. } => Some(parts.as_slice()),
                _ => None,
            }).flatten().cloned().collect();
            assert_eq!(shown, saved[..3]);
            assert_eq!(saved.len(), if failure { 4 } else { 3 });
            assert_eq!(saved[0].source, "¿Listo?");
            assert_eq!(saved[1].text, "Yes.");
            assert_eq!(saved[1].speaker, Some(2));
            assert!(saved[2].overlapping && saved[2].speaker.is_none());
            std::fs::remove_dir_all(dir).unwrap();
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_jump_in_file_time_cannot_expire_an_earlier_line() {
        let events = Arc::new(Collect::default());
        let engine = HostedEngine::new("en", None, None, true, events.clone());
        engine.finish("First", "", 12_000, 12_150);
        engine.finish("Second", "", 23_000, 23_150);
        engine.add_speaker(1, 12_000, 12_150);
        engine.speakers_covered(12_150);
        assert!(matches!(events.0.lock().unwrap().last(), Some(CaptionEvent::Speaker { segment: 1, speaker: 1 })));
        tokio::time::advance(std::time::Duration::from_millis(crate::captions::SPEAKER_WAIT_MS)).await;
        engine.finish("Third", "", 23_500, 23_700);
        assert!(matches!(events.0.lock().unwrap().last(), Some(CaptionEvent::SpeakerLayout { segment: 2, .. })));
        engine.stop();
    }

    #[test]
    fn calls_after_stop_are_ignored() {
        let collected = Arc::new(Collect::default());
        let hosted = HostedEngine::new("en", None, None, false, collected.clone());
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
        let hosted = Arc::new(HostedEngine::new("en", None, None, false, listener.clone()));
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
