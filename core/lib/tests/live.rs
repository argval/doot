//! Live tests: real Gemini Live through the public `Engine` API, at real-time speed.
//! They cost a little money and need `GEMINI_API_KEY` in the environment (a
//! repo-root `.env` works). `GEMINI_MODEL` replaces the default model.
//! Run with: cargo test -p doot-core --test live -- --ignored --nocapture

use doot_core::{CONNECTED, CaptionEvent, CaptionListener, Engine, EngineConfig, Secret, TranslationStatus};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Events with the time they arrived, so the test can wait for quiet.
struct Collect(Mutex<Vec<(Instant, CaptionEvent)>>);

impl CaptionListener for Collect {
    fn on_event(&self, event: CaptionEvent) {
        println!("{event:?}");
        self.0.lock().unwrap().push((Instant::now(), event));
    }
}

fn read_wav(name: &str) -> (Vec<f32>, u32) {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../testdata").join(name);
    let mut reader = hound::WavReader::open(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let spec = reader.spec();
    let samples = reader.samples::<i16>().map(|s| f32::from(s.unwrap()) / 32768.0).collect();
    (samples, spec.sample_rate)
}

/// What one segment received, in order.
#[derive(Default, Debug)]
struct Segment {
    source_final: Option<String>,
    translation_final: Option<String>,
    revisions: Vec<u32>,
    after_final: usize,
}

/// Feeds `wav` in real time and returns the segments. Checks the event order on the way.
fn run(wav: &str, src: &str, dst: Option<&str>) -> BTreeMap<u64, Segment> {
    let _ = dotenvy::dotenv();
    let key = std::env::var("GEMINI_API_KEY").expect("set GEMINI_API_KEY (a repo-root .env works) to run the live tests");
    let mut config = EngineConfig::new(src, dst.map(String::from), Secret::new(key));
    config.model = std::env::var("GEMINI_MODEL").ok();

    let (samples, rate) = read_wav(wav);
    let collected = Arc::new(Collect(Mutex::new(Vec::new())));
    let engine = Engine::new(config, collected.clone()).expect("engine starts");
    let events = || collected.0.lock().unwrap().iter().map(|(_, e)| e.clone()).collect::<Vec<_>>();

    let waited = Instant::now();
    while !events().iter().any(|e| matches!(e, CaptionEvent::Status { message } if message == CONNECTED)) {
        assert!(waited.elapsed() < Duration::from_secs(15), "Gemini did not connect: {:?}", events());
        std::thread::sleep(Duration::from_millis(50));
    }

    let chunk = rate as usize / 20; // 50 ms
    let tail = vec![0.0f32; rate as usize * 3]; // silence lets the service end the last utterance
    let start = Instant::now();
    let mut sent = 0;
    for part in samples.chunks(chunk).chain(tail.chunks(chunk)) {
        engine.push_audio(part.to_vec(), rate);
        sent += part.len();
        std::thread::sleep((start + Duration::from_secs_f64(sent as f64 / f64::from(rate))).saturating_duration_since(Instant::now()));
    }
    // Captions trail the audio by a few seconds. Wait for 4 s without an event.
    let end = Instant::now();
    while collected.0.lock().unwrap().last().is_none_or(|(at, _)| at.elapsed() < Duration::from_secs(4)) && end.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(250));
    }
    engine.stop();

    let mut segments: BTreeMap<u64, Segment> = BTreeMap::new();
    for event in events() {
        match event {
            CaptionEvent::SourcePartial { segment, .. } => {
                let s = segments.entry(segment).or_default();
                s.after_final += usize::from(s.source_final.is_some());
            }
            CaptionEvent::SourceFinal { segment, text } => {
                let s = segments.entry(segment).or_default();
                assert!(s.source_final.is_none(), "two source finals for #{segment}");
                s.source_final = Some(text);
            }
            CaptionEvent::Translation { segment, committed, tentative, status, revision } => {
                let s = segments.entry(segment).or_default();
                s.after_final += usize::from(s.translation_final.is_some());
                s.revisions.push(revision);
                if status == TranslationStatus::Final {
                    assert!(s.source_final.is_some(), "final translation before the source final for #{segment}");
                    assert!(tentative.is_empty() && !committed.is_empty(), "bad final translation for #{segment}");
                    s.translation_final = Some(committed);
                }
            }
            CaptionEvent::Status { .. } => {}
            CaptionEvent::Error { message } => panic!("engine error: {message}"),
        }
    }
    assert!(!segments.is_empty(), "no captions arrived");
    for (id, s) in &segments {
        assert!(s.source_final.is_some(), "segment #{id} never finished: {s:?}");
        assert_eq!(s.after_final, 0, "events after the final for #{id}: {s:?}");
        assert!(s.revisions.iter().copied().eq(1..=s.revisions.len() as u32), "revisions of #{id} do not grow by one: {s:?}");
    }
    segments
}

#[test]
#[ignore = "needs GEMINI_API_KEY and costs money"]
fn live_translate_spanish_to_english() {
    let segments = run("es.wav", "es", Some("en"));
    let english: String = segments.values().filter_map(|s| s.translation_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("translation: {english}");
    // The clip says: "... cómo aprenden los ordenadores a entender el habla ..."
    assert!(english.contains("computer") || english.contains("speech"), "unexpected translation: {english}");
}

#[test]
#[ignore = "needs GEMINI_API_KEY and costs money"]
fn transcribe_live_english() {
    let segments = run("en.wav", "en", None);
    let text: String = segments.values().filter_map(|s| s.source_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("transcript: {text}");
    assert!(text.contains("computers") && text.contains("speech"), "unexpected transcript: {text}");
    assert!(segments.values().all(|s| s.revisions.is_empty()), "transcription only sends no translation");
    assert_eq!(text.matches("welcome to the show").count(), 1, "a split sentence was shown again: {text}");
}
