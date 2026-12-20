//! Turns provider events into the UI's caption events: assigns segment IDs and
//! translation revisions, labels finished captions with a speaker, and saves them to History.

use crate::config::EngineConfig;
use crate::event::{CaptionEvent, TranslationStatus};
use crate::history::{HistorySegment, HistoryWriter};
use crate::provider::ProviderEvent;
use crate::speakers::{self, Turn};
use crate::text::{normalize, stable_split};
use std::collections::VecDeque;
use tokio::time::Instant;

/// Status for a line that ended with source text only. The app clears it at the next translated line.
pub const UNTRANSLATED: &str = "The last line was not translated. It shows the original speech.";
/// Longest sound cue kept. Cues are short labels such as "[applause]".
pub const CUE_MAX_CHARS: usize = 40;
/// Speaker turns this far behind the newest one are forgotten. A line is finished long before.
const SPEAKER_MEMORY_MS: u64 = 60_000;
/// How long after its audio ends a finished line waits for its speaker. The speaker model's
/// labels come up to about 3 s after the audio.
pub const SPEAKER_WAIT_MS: u64 = 4_000;

/// Live cloud sessions have a wall-clock deadline. Apple imports can run faster than real time.
#[derive(PartialEq)]
enum SpeakerMode {
    Off,
    Live,
    Hosted,
}

/// A finished line whose speaker is not decided yet. It is saved to History when it is.
struct Waiting {
    segment: u64,
    deadline_ms: u64,
    saved: HistorySegment,
}

struct Open {
    id: u64,
    source: Track,
    translation: String,
    revision: u32,
    start_ms: u64,
}

struct Pending {
    segment: u64,
    revision: u32,
    source: String,
    start_ms: u64,
    end_ms: u64,
}

/// Source track of the open caption: the latest hypothesis and how
/// it is shown, a stable prefix that only grows and a tentative tail.
#[derive(Default)]
struct Track {
    heard: String,
    stable: String,
    tentative: String,
}

impl Track {
    /// Takes a new hypothesis. True when the shown split changed. Empty or repeated text changes nothing.
    fn hear(&mut self, text: &str) -> bool {
        if text.is_empty() || text == self.heard {
            return false;
        }
        let (stable, tentative) = stable_split(&self.heard, &self.stable, text);
        self.heard = text.to_owned();
        let changed = stable != self.stable || tentative != self.tentative;
        (self.stable, self.tentative) = (stable, tentative);
        changed
    }
}

pub struct Captions {
    translating: bool,
    started: Instant,
    last_id: u64,
    open: Option<Open>,
    pending: VecDeque<Pending>,
    history: Option<HistoryWriter>,
    /// Recent speaker turns from the host, oldest first.
    turns: VecDeque<Turn>,
    /// The host's speaker model labels lines, so finished lines wait for their speaker.
    speakers: SpeakerMode,
    /// Audio time up to which the speaker model has reported every turn.
    covered_ms: u64,
    /// Finished lines that wait for their speaker, oldest first.
    waiting: VecDeque<Waiting>,
    /// False after a History rewrite failed: it is reported once, and saving continues.
    rewrites: bool,
}

impl Captions {
    pub fn new(config: &EngineConfig) -> Self {
        let history = config.history_dir.clone().map(|dir| HistoryWriter::new(dir, &config.src_lang, config.dst_lang.as_deref()));
        Self {
            translating: config.dst_lang.is_some(),
            started: Instant::now(),
            last_id: 0,
            open: None,
            pending: VecDeque::new(),
            history,
            turns: VecDeque::new(),
            speakers: if config.speaker_labels { SpeakerMode::Live } else { SpeakerMode::Off },
            covered_ms: 0,
            waiting: VecDeque::new(),
            rewrites: true,
        }
    }

    /// The open segment. The first text of an utterance opens a new one.
    fn open(&mut self) -> &mut Open {
        let last_id = &mut self.last_id;
        let start_ms = self.started.elapsed().as_millis() as u64;
        self.open.get_or_insert_with(|| {
            *last_id += 1;
            Open { id: *last_id, source: Track::default(), translation: String::new(), revision: 0, start_ms }
        })
    }

    pub fn apply(&mut self, event: ProviderEvent) -> Vec<CaptionEvent> {
        let mut out = Vec::new();
        match event {
            ProviderEvent::Partial { source, translation } => {
                let translating = self.translating;
                let open = self.open();
                if open.source.hear(&source) {
                    let (committed, tentative) = (open.source.stable.clone(), open.source.tentative.clone());
                    out.push(CaptionEvent::SourcePartial { segment: open.id, committed, tentative });
                }
                // Later words can change the meaning of even the first translated word.
                if translating && !translation.is_empty() && open.translation != translation {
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
            ProviderEvent::TranslationPending { source, start, end } => {
                out = self.translation_pending(source, self.ms(start), self.ms(end));
            }
            ProviderEvent::TranslationReady { translation } => out = self.translation_ready(translation),
            ProviderEvent::Final { source, translation, start, end } => {
                let (start_ms, end_ms) = (self.ms(start), self.ms(end));
                out = self.finish(source, translation, start_ms, end_ms);
            }
            ProviderEvent::Warning(message) => out.push(CaptionEvent::Status { message }),
            // The engine handles the end of a connection.
            ProviderEvent::Reconnect | ProviderEvent::Closed(_) | ProviderEvent::Failed(_) => {}
        }
        out
    }

    /// Release the live slot now. The translator returns results in the same order.
    pub fn translation_pending(&mut self, source: String, start_ms: u64, end_ms: u64) -> Vec<CaptionEvent> {
        let open = self.open();
        let (segment, revision) = (open.id, open.revision + 1);
        self.open = None;
        self.pending.push_back(Pending { segment, revision, source: source.clone(), start_ms, end_ms });
        vec![CaptionEvent::SourceFinal { segment, text: source }]
    }

    pub fn translation_ready(&mut self, translation: String) -> Vec<CaptionEvent> {
        let Some(line) = self.pending.pop_front() else { return Vec::new() };
        self.complete(line, translation)
    }

    /// A disconnected translator cannot answer. Keep its sources out of the next connection's queue.
    pub fn finish_pending(&mut self) -> Vec<CaptionEvent> {
        let mut out = Vec::new();
        while let Some(line) = self.pending.pop_front() {
            out.extend(self.complete(line, String::new()));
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

    /// Finishes and saves a caption the provider left open, with its latest text (a final
    /// replaces the stable part too). For a provider that ended without a Final, such as one
    /// that Stop gave up on.
    pub fn finish_open(&mut self) -> Vec<CaptionEvent> {
        let Some(open) = self.open.take().filter(|o| !o.source.heard.is_empty() || !o.translation.is_empty()) else {
            return Vec::new();
        };
        let end_ms = self.ms(Instant::now());
        self.close(open.id, open.revision + 1, open.source.heard, open.translation, open.start_ms, end_ms)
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
        if self.open.as_ref().is_some_and(|o| o.source.heard.is_empty() && o.translation.is_empty()) {
            self.open = None;
        }
        self.last_id += 1;
        let (source, translation) = if self.translating { (String::new(), text) } else { (text, String::new()) };
        self.close(self.last_id, 1, source, translation, at_ms, at_ms)
    }

    pub(crate) fn enable_hosted_speakers(&mut self) {
        self.speakers = SpeakerMode::Hosted;
    }

    pub(crate) fn stop_speakers(&mut self) -> Vec<CaptionEvent> {
        let out = self.settle_all();
        self.speakers = SpeakerMode::Off;
        self.turns.clear();
        out
    }

    /// A span where one speaker talked, from the host's speaker model. Times are audio
    /// positions in ms from the session start, as for captions.
    pub fn add_speaker(&mut self, speaker: u8, start_ms: u64, end_ms: u64) {
        if self.speakers == SpeakerMode::Off || !(1..=8).contains(&speaker) || end_ms <= start_ms {
            return;
        }
        self.turns.push_back(Turn { speaker, start_ms, end_ms });
        while self.turns.front().is_some_and(|t| t.end_ms.saturating_add(SPEAKER_MEMORY_MS) < end_ms) {
            self.turns.pop_front();
        }
    }

    /// The speaker model has reported every turn up to `covered_ms`. Decides the waiting lines
    /// that end before it.
    pub fn speakers_covered(&mut self, covered_ms: u64, now_ms: u64) -> Vec<CaptionEvent> {
        self.covered_ms = self.covered_ms.max(covered_ms);
        self.settle(now_ms)
    }

    /// Decide a line when the model covers it or the session clock reaches its deadline.
    pub fn settle(&mut self, now_ms: u64) -> Vec<CaptionEvent> {
        let (covered, mut out) = (self.covered_ms, Vec::new());
        let (due, wait): (VecDeque<_>, VecDeque<_>) = std::mem::take(&mut self.waiting)
            .into_iter()
            .partition(|w| covered >= w.saved.end_ms || now_ms >= w.deadline_ms);
        self.waiting = wait;
        for line in due {
            out.extend(self.decide(line));
        }
        out
    }

    /// Decides every waiting line with the turns known now. For the end of a session.
    pub fn settle_all(&mut self) -> Vec<CaptionEvent> {
        std::mem::take(&mut self.waiting).into_iter().flat_map(|line| self.decide(line)).collect()
    }

    /// When the oldest waiting line stops waiting for the speaker model.
    pub fn next_deadline(&self) -> Option<Instant> {
        let deadline = self.waiting.iter().map(|w| w.deadline_ms).min()?;
        self.started.checked_add(std::time::Duration::from_millis(deadline))
    }

    /// A delayed layout replaces the original segment without replaying its text events.
    fn decide(&mut self, line: Waiting) -> Vec<CaptionEvent> {
        let Waiting { segment, saved, .. } = line;
        let mut out = Vec::new();
        let parts = speakers::layout(saved, &self.turns);
        for part in &parts {
            self.save(part, &mut out);
        }
        if parts.len() == 1 && let Some(speaker) = parts[0].speaker {
            out.push(CaptionEvent::Speaker { segment, speaker });
        } else {
            out.push(CaptionEvent::SpeakerLayout { segment, parts });
        }
        out
    }

    fn save(&mut self, saved: &HistorySegment, out: &mut Vec<CaptionEvent>) {
        if let Some(writer) = self.history.as_mut().filter(|_| !saved.text.is_empty() || !saved.source.is_empty())
            && let Err(e) = writer.append(saved)
        {
            self.history = None;
            out.push(CaptionEvent::Error { message: format!("Could not save this session to History: {e}") });
        }
    }

    /// Applies `fix` to the source and shown text of the finished lines of this session: the
    /// lines that wait for their speaker, and the lines saved in History (see
    /// `HistoryWriter::rewrite`). The app is not told: it keeps a finished line as it was shown.
    pub fn correct(&mut self, fix: impl Fn(&str) -> String) -> Vec<CaptionEvent> {
        for line in &mut self.pending {
            line.source = fix(&line.source);
        }
        for line in &mut self.waiting {
            line.saved.source = fix(&line.saved.source);
            line.saved.text = fix(&line.saved.text);
        }
        let Some(writer) = self.history.as_ref().filter(|_| self.rewrites) else { return Vec::new() };
        match writer.rewrite(|saved| HistorySegment { source: fix(&saved.source), text: fix(&saved.text), ..saved.clone() }) {
            Ok(_) => Vec::new(),
            Err(e) => {
                // Report once and stop: the old file is kept, and new lines are still saved.
                tracing::warn!("could not correct names in History: {e}");
                self.rewrites = false;
                vec![CaptionEvent::Status { message: format!("Could not correct names in the saved lines: {e}") }]
            }
        }
    }

    /// Sends the final text events of a segment. With speaker labels on, the segment then
    /// waits for its speaker (see `settle`); without them, it is saved at once.
    fn close(&mut self, segment: u64, revision: u32, source: String, translation: String, start_ms: u64, end_ms: u64) -> Vec<CaptionEvent> {
        let mut out = vec![CaptionEvent::SourceFinal { segment, text: source.clone() }];
        out.extend(self.complete(Pending { segment, revision, source, start_ms, end_ms }, translation));
        out
    }

    fn complete(&mut self, line: Pending, translation: String) -> Vec<CaptionEvent> {
        let Pending { segment, revision, source, start_ms, end_ms } = line;
        let mut out = Vec::new();
        let saved = if !self.translating {
            HistorySegment { source: String::new(), text: source, start_ms, end_ms, speaker: None, overlapping: false }
        } else {
            if translation.is_empty() {
                tracing::warn!(segment, "a line finished without a translation");
                out.push(CaptionEvent::Translation {
                    segment, committed: String::new(), tentative: String::new(), status: TranslationStatus::Unavailable, revision,
                });
                out.push(CaptionEvent::Status { message: UNTRANSLATED.into() });
            } else {
                let committed = translation.clone();
                out.push(CaptionEvent::Translation { segment, committed, tentative: String::new(), status: TranslationStatus::Final, revision });
            }
            HistorySegment { source, text: translation, start_ms, end_ms, speaker: None, overlapping: false }
        };
        // The speaker event follows the text events: the app labels only a line it shows.
        if self.speakers != SpeakerMode::Off && end_ms > start_ms {
            let now_ms = self.ms(Instant::now());
            // Apple media positions can jump across gaps or advance faster than processing time.
            let wait_from = if self.speakers == SpeakerMode::Hosted { now_ms } else { end_ms };
            self.waiting.push_back(Waiting { segment, saved, deadline_ms: wait_from.saturating_add(SPEAKER_WAIT_MS) });
            out.extend(self.settle(now_ms));
        } else {
            self.save(&saved, &mut out);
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

    fn live_translation(segment: u64, committed: &str, tentative: &str, revision: u32) -> CaptionEvent {
        CaptionEvent::Translation { segment, committed: committed.into(), tentative: tentative.into(), status: TranslationStatus::Tentative, revision }
    }

    fn source(segment: u64, committed: &str, tentative: &str) -> CaptionEvent {
        CaptionEvent::SourcePartial { segment, committed: committed.into(), tentative: tentative.into() }
    }

    #[test]
    fn segments_get_ids_and_translations_get_growing_revisions() {
        let mut captions = Captions::new(&EngineConfig::new("es", Some("en".into()), Secret::new("k")));
        use TranslationStatus::{Final, Tentative};
        assert_eq!(captions.apply(partial("", "Hello")), vec![translation(1, "Hello", Tentative, 1)], "a translation can come first");
        assert_eq!(
            captions.apply(partial("Hola mundo", "Hello world")),
            vec![source(1, "", "Hola mundo"), live_translation(1, "", "Hello world", 2)]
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
            vec![CaptionEvent::SourceFinal { segment: 2, text: "ruido".into() }, translation(2, "", TranslationStatus::Unavailable, 1),
                 CaptionEvent::Status { message: UNTRANSLATED.into() }]
        );
        assert_eq!(captions.apply(ProviderEvent::Warning("slow".into())), vec![CaptionEvent::Status { message: "slow".into() }]);
    }

    #[test]
    fn a_translation_can_revise_the_first_words_when_context_arrives() {
        let mut captions = Captions::new(&EngineConfig::new("en", Some("es".into()), Secret::new("")));
        captions.apply(partial("", "El banco"));
        captions.apply(partial("", "El banco de"));
        assert_eq!(captions.apply(partial("", "La orilla del río")), [live_translation(1, "", "La orilla del río", 3)]);
    }

    #[test]
    fn transcription_only_sends_no_translation() {
        let mut captions = Captions::new(&EngineConfig::new("en", None, Secret::new("k")));
        assert_eq!(captions.apply(partial("Hello", "ignored")), vec![source(1, "", "Hello")]);
        assert_eq!(captions.apply(done("Hello.", "")), vec![CaptionEvent::SourceFinal { segment: 1, text: "Hello.".into() }]);
    }

    #[test]
    fn live_text_shows_a_stable_prefix_that_only_grows_and_the_final_replaces_it() {
        for translating in [false, true] {
            let mut captions = Captions::new(&EngineConfig::new("es", translating.then(|| "en".to_owned()), Secret::new("k")));
            // Source words stabilize while translation drafts remain replaceable.
            let steps = [
                ("Hola", "", "Hola", "the first hypothesis has nothing stable"),
                ("Hola mundo", "Hola", " mundo", "growth: the agreed word becomes stable"),
                ("Hola mundo que tal", "Hola mundo", " que tal", ""),
                ("Hola mundo qué tal", "Hola mundo", " qué tal", "a revised tail stays tentative"),
                ("Hola mando qué tal estás", "Hola mundo", " qué tal estás", "a revision inside the stable part does not shrink it"),
            ];
            for (revision, (text, committed, tentative, why)) in (1..).zip(steps) {
                let mut expected = vec![source(1, committed, tentative)];
                if translating {
                    expected.push(live_translation(1, "", text, revision));
                }
                assert_eq!(captions.apply(partial(text, text)), expected, "{why} (translating: {translating})");
            }
            assert!(captions.apply(partial("Hola mando qué tal estás", "Hola mando qué tal estás")).is_empty(), "an unchanged repeat sends nothing");
            let mut expected = vec![CaptionEvent::SourceFinal { segment: 1, text: "Hola mando, ¿qué tal?".into() }];
            if translating {
                expected.push(translation(1, "Hello, how are you?", TranslationStatus::Final, 6));
            }
            assert_eq!(captions.apply(done("Hola mando, ¿qué tal?", "Hello, how are you?")), expected, "the final replaces everything");
        }

        let mut spaceless = Captions::new(&EngineConfig::new("ja", None, Secret::new("k")));
        spaceless.apply(partial("これは", ""));
        assert_eq!(spaceless.apply(partial("これは文です", "")), vec![source(1, "これは", "文です")], "text without spaces agrees per character");
    }

    #[test]
    fn a_cue_is_its_own_segment_and_the_open_caption_continues() {
        use TranslationStatus::Final;
        let mut captions = Captions::new(&EngineConfig::new("es", Some("en".into()), Secret::new("k")));
        captions.apply(partial("Hola", "Hello"));
        assert_eq!(
            captions.cue("  [applause] ", 500),
            vec![CaptionEvent::SourceFinal { segment: 2, text: String::new() }, translation(2, "[applause]", Final, 1)],
            "with translation on, the cue is a final translated line"
        );
        assert!(captions.cue(" \n ", 600).is_empty(), "a blank cue is ignored");
        assert_eq!(captions.cue(&"x".repeat(100), 700).len(), 2);
        assert_eq!(captions.apply(partial("Hola mundo", "")), vec![source(1, "Hola", " mundo")]);
        assert_eq!(captions.apply(partial("", "Hello world")), vec![live_translation(1, "", "Hello world", 2)]);
        assert_eq!(captions.apply(done("Hola mundo.", "Hello world.")), vec![CaptionEvent::SourceFinal { segment: 1, text: "Hola mundo.".into() }, translation(1, "Hello world.", Final, 3)]);
        assert_eq!(captions.apply(partial("Adiós", "")), vec![source(4, "", "Adiós")], "IDs keep growing after cues");

        let mut plain = Captions::new(&EngineConfig::new("en", None, Secret::new("k")));
        plain.apply(partial("", "not shown")); // opens a caption that shows nothing
        assert_eq!(plain.cue("[music]", 0), vec![CaptionEvent::SourceFinal { segment: 2, text: "[music]".into() }], "with translation off, a final source line");
        assert_eq!(plain.apply(partial("Hi", "")), vec![source(3, "", "Hi")], "a caption that showed nothing gets an ID above the cue");
        let long = plain.cue(&format!("{} y", "x".repeat(CUE_MAX_CHARS - 1)), 0);
        assert_eq!(long, vec![CaptionEvent::SourceFinal { segment: 4, text: "x".repeat(CUE_MAX_CHARS - 1) }], "cut to the limit without a trailing space");
    }

    #[test]
    fn late_speaker_turns_separate_a_short_reply_and_a_long_pause_in_history() {
        let dir = std::env::temp_dir().join(format!("doot-turns-{}", std::process::id()));
        let mut config = EngineConfig::new("en", None, Secret::new("k"));
        config.speaker_labels = true;
        config.history_dir = Some(dir.clone());
        let mut captions = Captions::new(&config);
        for (start, reply) in [(0, 2), (5_000, 1)] {
            let events = captions.finish("Ready? Yes.".into(), String::new(), start, start + 4_100);
            assert!(matches!(&events[..], [CaptionEvent::SourceFinal { .. }]));
            captions.add_speaker(1, start, start + 1_700);
            captions.add_speaker(reply, start + 3_800, start + 4_100);
            captions.speakers_covered(start + 4_100, start + 4_200);
        }
        let rows = crate::history::load(&dir, &crate::history::list(&dir, "").unwrap()[0].id).unwrap().segments;
        std::fs::remove_dir_all(dir).unwrap();
        let shown: Vec<_> = rows.iter().map(|s| (s.text.as_str(), s.speaker, s.start_ms, s.end_ms)).collect();
        assert_eq!(shown, [
            ("Ready?", Some(1), 0, 1_700), ("Yes.", Some(2), 3_800, 4_100),
            ("Ready?", Some(1), 5_000, 6_700), ("Yes.", Some(1), 8_800, 9_100),
        ]);
    }

    #[test]
    fn a_delayed_translation_keeps_the_original_speaker_and_audio_span() {
        let mut config = EngineConfig::new("es", Some("en".into()), Secret::new("k"));
        config.speaker_labels = true;
        let mut captions = Captions::new(&config);
        captions.translation_pending("Uno".into(), 0, 500);
        captions.apply(partial("Dos", ""));
        captions.add_speaker(1, 0, 500);
        captions.add_speaker(2, 600, 1_500);
        captions.speakers_covered(1_500, 1_500);
        assert_eq!(captions.translation_ready("One".into()), [
            translation(1, "One", TranslationStatus::Final, 1),
            CaptionEvent::Speaker { segment: 1, speaker: 1 },
        ]);
        assert_eq!(captions.finish("Dos".into(), "Two".into(), 600, 1_500).last(),
            Some(&CaptionEvent::Speaker { segment: 2, speaker: 2 }));
    }

    #[test]
    fn a_finished_line_waits_for_its_speaker_then_is_saved_with_it() {
        let dir = std::env::temp_dir().join(format!("doot-captions-speaker-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut config = EngineConfig::new("es", Some("en".into()), Secret::new("k"));
        config.history_dir = Some(dir.clone());
        config.speaker_labels = true;
        let mut captions = Captions::new(&config);
        let speakers = |events: &[CaptionEvent]| -> Vec<(u64, u8)> {
            events.iter().filter_map(|e| if let CaptionEvent::Speaker { segment, speaker } = e { Some((*segment, *speaker)) } else { None }).collect()
        };
        let saved = |dir: &std::path::Path| -> Vec<Option<u8>> {
            let Some(id) = crate::history::list(dir, "").unwrap().first().map(|s| s.id.clone()) else { return Vec::new() };
            crate::history::load(dir, &id).unwrap().segments.iter().map(|s| s.speaker).collect()
        };

        // The model has covered only part of the line: the text shows, the speaker waits.
        captions.add_speaker(1, 0, 400);
        captions.speakers_covered(400, 0);
        assert_eq!(
            captions.finish("Hola.".into(), "Hello.".into(), 0, 1_000),
            vec![CaptionEvent::SourceFinal { segment: 1, text: "Hola.".into() }, translation(1, "Hello.", TranslationStatus::Final, 1)],
            "the text events do not wait"
        );
        assert!(saved(&dir).is_empty(), "History waits for the speaker too");
        captions.add_speaker(2, 400, 1_000);
        captions.add_speaker(1, 5_000, 6_000); // after the line: does not count
        assert_eq!(speakers(&captions.speakers_covered(1_000, 0)), vec![(1, 2)], "covered: the speaker who talked longest");
        assert_eq!(saved(&dir), vec![Some(2)]);

        // Equal time goes to the lower number. A line with no turn in it gets no speaker event.
        captions.add_speaker(3, 2_000, 2_500);
        captions.add_speaker(2, 2_500, 3_000);
        captions.speakers_covered(4_000, 0);
        assert_eq!(speakers(&captions.finish("a".into(), "b".into(), 2_000, 3_000)), vec![(2, 2)], "already covered: decided at once");
        assert!(speakers(&captions.finish("c".into(), "d".into(), 3_000, 4_000)).is_empty());
        assert!(speakers(&captions.cue("[music]", 3_500)).is_empty(), "a sound cue has no speaker");

        // A model that falls behind: the line is decided `SPEAKER_WAIT_MS` after its audio ends.
        captions.add_speaker(1, 10_000, 12_000);
        captions.finish("e".into(), "f".into(), 10_000, 12_000);
        assert_eq!(captions.next_deadline(), Some(captions.started + std::time::Duration::from_millis(12_000 + SPEAKER_WAIT_MS)));
        assert!(captions.settle(12_000 + SPEAKER_WAIT_MS - 1).is_empty());
        assert_eq!(speakers(&captions.settle(12_000 + SPEAKER_WAIT_MS)), vec![(5, 1)]);
        assert_eq!(captions.next_deadline(), None);

        // At the end of a session every waiting line is decided and saved.
        captions.finish("g".into(), "h".into(), 20_000, 21_000);
        assert!(matches!(&captions.settle_all()[..], [CaptionEvent::SpeakerLayout { segment: 6, parts }]
            if parts.len() == 1 && parts[0].speaker.is_none() && !parts[0].overlapping));
        drop(captions);
        assert_eq!(saved(&dir), vec![Some(2), Some(2), None, None, Some(1), None], "History keeps the speaker of each line");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_failed_correction_is_reported_once_and_saving_continues() {
        let dir = std::env::temp_dir().join(format!("doot-captions-correct-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut config = EngineConfig::new("en", None, Secret::new("k"));
        config.history_dir = Some(dir.clone());
        let mut captions = Captions::new(&config);
        captions.finish("Embappe scores.".into(), String::new(), 0, 1_000);
        let file = std::fs::read_dir(&dir).unwrap().next().unwrap().unwrap().path();
        std::fs::create_dir(file.with_extension("jsonl.tmp")).unwrap();
        let fix = |text: &str| text.replace("Embappe", "Mbappé");
        assert!(matches!(captions.correct(fix).as_slice(), [CaptionEvent::Status { message }] if message.starts_with("Could not correct names")));
        assert!(captions.correct(fix).is_empty(), "reported once");
        captions.finish("Bye.".into(), String::new(), 1_000, 2_000);
        let id = crate::history::list(&dir, "").unwrap()[0].id.clone();
        let texts: Vec<_> = crate::history::load(&dir, &id).unwrap().segments.into_iter().map(|s| s.text).collect();
        assert_eq!(texts, ["Embappe scores.", "Bye."]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn without_speaker_labels_a_line_is_saved_at_once() {
        let mut captions = Captions::new(&EngineConfig::new("en", None, Secret::new("k")));
        captions.finish("Hi.".into(), String::new(), 0, 1_000);
        assert_eq!(captions.next_deadline(), None);
    }
}
