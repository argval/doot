//! Live tests: real Deepgram + real LLM through the public `Engine` API, at real-time speed.
//! They cost a little money and need keys in the environment (a repo-root `.env` works):
//!   DEEPGRAM_API_KEY, LLM_API_KEY or OPENAI_API_KEY, LLM_TENTATIVE_MODEL, LLM_FINAL_MODEL
//! and optionally LLM_REASONING_EFFORT (e.g. "low").
//! Run with: cargo test -p doot-core --test live -- --ignored --nocapture

use doot_core::{CaptionEvent, CaptionListener, Engine, EngineConfig, Secret, TranslationStatus};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Events with the time they arrived, so the test can wait for quiet.
struct Collect(Mutex<Vec<(Instant, CaptionEvent)>>);

impl CaptionListener for Collect {
    fn on_event(&self, event: CaptionEvent) {
        self.0.lock().unwrap().push((Instant::now(), event));
    }
}

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("set {name} (a repo-root .env works) to run the live tests"))
}

fn read_wav(name: &str) -> (Vec<f32>, u32) {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../testdata").join(name);
    let mut reader = hound::WavReader::open(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let spec = reader.spec();
    let samples = reader.samples::<i16>().map(|s| f32::from(s.unwrap()) / 32768.0).collect();
    (samples, spec.sample_rate)
}

/// Feed `wav` in real time and return every event.
fn run(wav: &str, src: &str, dst: Option<&str>) -> Vec<CaptionEvent> {
    let _ = dotenvy::dotenv();
    let llm_key = std::env::var("LLM_API_KEY").or_else(|_| std::env::var("OPENAI_API_KEY")).unwrap_or_default();
    let (tentative, final_model) = if dst.is_some() {
        (env("LLM_TENTATIVE_MODEL"), env("LLM_FINAL_MODEL"))
    } else {
        Default::default()
    };
    let mut cfg = EngineConfig::new(src, dst.map(String::from), Secret::new(env("DEEPGRAM_API_KEY")), Secret::new(llm_key), tentative, final_model);
    cfg.llm_reasoning_effort = std::env::var("LLM_REASONING_EFFORT").ok();

    let (samples, rate) = read_wav(wav);
    let collected = Arc::new(Collect(Mutex::new(Vec::new())));
    let engine = Engine::new(cfg, collected.clone()).expect("engine starts");

    let snapshot = || collected.0.lock().unwrap().iter().map(|(_, e)| e.clone()).collect::<Vec<_>>();
    let last_event_at = || collected.0.lock().unwrap().last().map(|(t, _)| *t);
    let t = Instant::now();
    while !snapshot().iter().any(|e| matches!(e, CaptionEvent::Status { message } if message.contains("ASR connected"))) {
        assert!(t.elapsed() < Duration::from_secs(15), "ASR did not connect");
        std::thread::sleep(Duration::from_millis(50));
    }

    let chunk = rate as usize / 20; // 50 ms
    let tail = vec![0.0f32; rate as usize * 2]; // silence closes the VAD gate
    let start = Instant::now();
    let mut sent = 0;
    for part in samples.chunks(chunk).chain(tail.chunks(chunk)) {
        engine.push_audio(part.to_vec(), rate);
        sent += part.len();
        std::thread::sleep((start + Duration::from_secs_f64(sent as f64 / f64::from(rate))).saturating_duration_since(Instant::now()));
    }

    // Wait until every segment that opened is finished (source final, and final translation
    // when translating) and nothing has arrived for 3 s. The ASR answers a few seconds late.
    let end = Instant::now();
    loop {
        std::thread::sleep(Duration::from_millis(250));
        let events = snapshot();
        let ids = |f: fn(&CaptionEvent) -> Option<u64>| events.iter().filter_map(f).collect::<std::collections::BTreeSet<u64>>();
        let opened = ids(|e| match e {
            CaptionEvent::SourcePartial { segment, .. } | CaptionEvent::SourceFinal { segment, .. } => Some(*segment),
            _ => None,
        });
        let finished = ids(|e| if let CaptionEvent::SourceFinal { segment, .. } = e { Some(*segment) } else { None });
        let translated = ids(|e| match e {
            CaptionEvent::Translation { segment, status: TranslationStatus::Final, .. } => Some(*segment),
            _ => None,
        });
        let all_done = !finished.is_empty() && opened == finished && (dst.is_none() || finished == translated);
        let quiet = last_event_at().is_some_and(|t| t.elapsed() > Duration::from_secs(3));
        if (all_done && quiet) || end.elapsed() > Duration::from_secs(45) {
            break;
        }
    }
    engine.stop();
    let events = snapshot();
    for e in &events {
        println!("{e:?}");
    }
    events
}

fn source_text(events: &[CaptionEvent]) -> String {
    events
        .iter()
        .filter_map(|e| if let CaptionEvent::SourceFinal { text, .. } = e { Some(text.as_str()) } else { None })
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

/// Invariants every run must satisfy, whatever the services say.
fn check_translation_invariants(events: &[CaptionEvent]) {
    let mut per_segment: BTreeMap<u64, Vec<(&str, &str, TranslationStatus, u32)>> = BTreeMap::new();
    for e in events {
        if let CaptionEvent::Translation { segment, committed, tentative, status, revision } = e {
            per_segment.entry(*segment).or_default().push((committed, tentative, *status, *revision));
        }
    }
    assert!(!per_segment.is_empty(), "no translation events at all");
    for (segment, list) in &per_segment {
        let mut prev_committed = "";
        for (i, (committed, tentative, status, revision)) in list.iter().enumerate() {
            assert_eq!(*revision as usize, i + 1, "segment {segment}: revision must grow by one");
            if *status != TranslationStatus::Final {
                assert!(committed.starts_with(prev_committed), "segment {segment}: committed text was rewritten: {prev_committed:?} -> {committed:?}");
                prev_committed = committed;
            } else {
                assert!(tentative.is_empty() && !committed.is_empty(), "segment {segment}: bad final");
                assert_eq!(i, list.len() - 1, "segment {segment}: nothing may follow the final");
            }
        }
        assert_eq!(list.last().map(|l| l.2), Some(TranslationStatus::Final), "segment {segment}: last event must be Final");
    }
    // Source final always comes before the final translation of the same segment.
    for (i, e) in events.iter().enumerate() {
        if let CaptionEvent::Translation { segment, status: TranslationStatus::Final, .. } = e {
            let source_at = events.iter().position(|x| matches!(x, CaptionEvent::SourceFinal { segment: s, .. } if s == segment));
            assert!(source_at.is_some_and(|p| p < i), "segment {segment}: SourceFinal must precede Final translation");
        }
    }
    assert!(!events.iter().any(|e| matches!(e, CaptionEvent::Error { .. })), "unexpected Error event");
}

fn final_translation_text(events: &[CaptionEvent]) -> String {
    events
        .iter()
        .filter_map(|e| match e {
            CaptionEvent::Translation { committed, status: TranslationStatus::Final, .. } => Some(committed.as_str()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

#[test]
#[ignore = "live: real Deepgram + LLM, ~25 s, costs a little"]
fn english_to_german() {
    let events = run("en.wav", "en", Some("de"));
    let src = source_text(&events);
    assert!(src.contains("welcome") && src.contains("computers"), "source text: {src}");
    check_translation_invariants(&events);
    let de = final_translation_text(&events);
    assert!(de.contains("computer") && de.contains("willkommen"), "German text: {de}");
    // Partial translation really happened before the final.
    assert!(
        events.iter().any(|e| matches!(e, CaptionEvent::Translation { status: TranslationStatus::Tentative | TranslationStatus::Committed, .. })),
        "no tentative or committed translation was produced"
    );
}

#[test]
#[ignore = "live: real Deepgram + LLM, ~25 s, costs a little"]
fn german_to_english() {
    let events = run("de.wav", "de", Some("en"));
    let src = source_text(&events);
    assert!(src.contains("willkommen") && src.contains("computer"), "source text: {src}");
    check_translation_invariants(&events);
    let en = final_translation_text(&events);
    assert!(en.contains("welcome") && en.contains("computer"), "English text: {en}");
}

#[test]
#[ignore = "live: real Deepgram, ~20 s, costs a little"]
fn spanish_transcription_only_makes_no_translation() {
    let events = run("es.wav", "es", None);
    let src = source_text(&events);
    assert!(src.contains("bienvenidos") && src.contains("interesante"), "source text: {src}");
    assert!(!events.iter().any(|e| matches!(e, CaptionEvent::Translation { .. })), "transcription-only must not translate");
}
