//! Live tests: Gemini, OpenAI and Sarvam through the public `Engine` API,
//! at real-time speed. They cost a little money and need the matching provider
//! key in the environment (a repo-root `.env` works). `GEMINI_MODEL`
//! replaces the default Gemini model.
//! Run with: cargo test -p doot-core --test live -- --ignored --nocapture

use doot_core::openai::OpenAiRealtime;
use doot_core::sarvam::SarvamRealtime;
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

/// Feeds `wav` in real time and returns the segments and the status messages.
/// Checks the event order on the way.
fn run(wav: &str, src: &str, dst: Option<&str>, silence_gate: bool, openai: bool) -> (BTreeMap<u64, Segment>, Vec<String>) {
    run_provider(wav, src, dst, silence_gate, if openai { "openai" } else { "gemini" })
}

/// Uses the selected service while keeping the same caption checks for all routes.
fn run_provider(wav: &str, src: &str, dst: Option<&str>, silence_gate: bool, provider: &str) -> (BTreeMap<u64, Segment>, Vec<String>) {
    let _ = dotenvy::dotenv();
    let name = match provider { "openai" => "OPENAI_API_KEY", "sarvam" => "SARVAM_API_KEY", _ => "GEMINI_API_KEY" };
    let key = std::env::var(name).unwrap_or_else(|_| panic!("set {name} (a repo-root .env works) to run the live tests"));
    let mut config = EngineConfig::new(src, dst.map(String::from), Secret::new(key));
    if provider == "gemini" {
        config.model = std::env::var("GEMINI_MODEL").ok();
    }
    config.silence_gate = silence_gate;

    let (samples, rate) = read_wav(wav);
    let collected = Arc::new(Collect(Mutex::new(Vec::new())));
    let engine = match provider {
        "openai" => {
            let provider = OpenAiRealtime::new(&config);
            Engine::with_provider(config, collected.clone(), provider)
        }
        "sarvam" => {
            let provider = SarvamRealtime::new(&config);
            Engine::with_provider(config, collected.clone(), provider)
        }
        _ => Engine::new(config, collected.clone()),
    }
    .expect("engine starts");
    let events = || collected.0.lock().unwrap().iter().map(|(_, e)| e.clone()).collect::<Vec<_>>();

    let waited = Instant::now();
    while !events().iter().any(|e| matches!(e, CaptionEvent::Status { message } if message == CONNECTED)) {
        assert!(waited.elapsed() < Duration::from_secs(15), "the service did not connect: {:?}", events());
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
    let mut statuses = Vec::new();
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
            // Only a host with a speaker model adds speakers. These tests have none.
            CaptionEvent::Speaker { .. } | CaptionEvent::SpeakerLayout { .. } | CaptionEvent::Context { .. } => {}
            CaptionEvent::Status { message } => statuses.push(message),
            CaptionEvent::Error { message } => panic!("engine error: {message}"),
            CaptionEvent::Account { problem } => panic!("account problem: {problem}"),
        }
    }
    assert!(!segments.is_empty(), "no captions arrived");
    for (id, s) in &segments {
        assert!(s.source_final.is_some(), "segment #{id} never finished: {s:?}");
        assert_eq!(s.after_final, 0, "events after the final for #{id}: {s:?}");
        assert!(s.revisions.iter().copied().eq(1..=s.revisions.len() as u32), "revisions of #{id} do not grow by one: {s:?}");
    }
    (segments, statuses)
}

#[test]
#[ignore = "needs GEMINI_API_KEY and costs money"]
fn live_translate_spanish_to_english() {
    let (segments, _) = run("es.wav", "es", Some("en"), false, false);
    let english: String = segments.values().filter_map(|s| s.translation_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("translation: {english}");
    // The clip says: "... cómo aprenden los ordenadores a entender el habla ..."
    assert!(english.contains("computer") || english.contains("speech"), "unexpected translation: {english}");
}

#[test]
#[ignore = "needs GEMINI_API_KEY and costs money"]
fn transcribe_live_english() {
    let (segments, _) = run("en.wav", "en", None, false, false);
    let text: String = segments.values().filter_map(|s| s.source_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("transcript: {text}");
    assert!(text.contains("computers") && text.contains("speech"), "unexpected transcript: {text}");
    assert!(segments.values().all(|s| s.revisions.is_empty()), "transcription only sends no translation");
    assert_eq!(text.matches("welcome to the show").count(), 1, "a split sentence was shown again: {text}");
}

/// The silence gate sends `audioStreamEnd` in the 4 s gap of `gap.wav`, then more audio
/// on the same connection. Checks that both preview models caption both parts without a
/// reconnect (a model that ignored the audio would trip stall detection or lose part 2).
#[test]
#[ignore = "needs GEMINI_API_KEY and costs money"]
fn silence_gate_resumes_audio_on_the_same_connection() {
    let one_connection = |statuses: &[String]| {
        assert_eq!(statuses.iter().filter(|s| *s == CONNECTED).count(), 1, "reconnected: {statuses:?}");
        assert!(!statuses.iter().any(|s| s.contains("reconnecting")), "stall detected: {statuses:?}");
    };
    let (segments, statuses) = run("gap.wav", "es", Some("en"), true, false);
    let english: String = segments.values().filter_map(|s| s.translation_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("translation: {english}");
    one_connection(&statuses);
    assert!(english.contains("welcome"), "part 1 missing: {english}");
    assert!(english.contains("computer") || english.contains("speech"), "part 2 missing: {english}");

    let (segments, statuses) = run("gap.wav", "es", None, true, false);
    let spanish: String = segments.values().filter_map(|s| s.source_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("transcript: {spanish}");
    one_connection(&statuses);
    assert!(spanish.contains("bienvenidos"), "part 1 missing: {spanish}");
    // Gemini's own speech detection lost "programa" and "ordenadores"; the core's marks keep them.
    assert!(spanish.contains("programa") && spanish.contains("ordenadores"), "words lost: {spanish}");
}

/// OpenAI for comparison: both sentences of `gap.wav`, each mode.
#[test]
#[ignore = "needs OPENAI_API_KEY and costs money"]
fn openai_translates_and_transcribes_both_sentences() {
    let (segments, _) = run("gap.wav", "es", Some("en"), false, true);
    let english: String = segments.values().filter_map(|s| s.translation_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("translation: {english}");
    assert!(english.contains("welcome") && english.contains("speech"), "unexpected translation: {english}");

    let (segments, _) = run("gap.wav", "es", None, false, true);
    let spanish: String = segments.values().filter_map(|s| s.source_final.clone()).collect::<Vec<_>>().join(" ").to_lowercase();
    println!("transcript: {spanish}");
    assert!(spanish.contains("programa") && spanish.contains("ordenadores"), "words lost: {spanish}");
}

/// Every finished sentence must appear only once across caption segments.
fn sarvam_captions(target: Option<&str>) {
    let (segments, _) = run_provider("hi.wav", "hi", target, true, "sarvam");
    let texts: Vec<_> = segments.values().filter_map(|s| {
        if target.is_some() { s.translation_final.as_deref() } else { s.source_final.as_deref() }
    }).collect();
    assert!(!texts.is_empty() && texts.iter().all(|s| !s.trim().is_empty()), "no finished captions");
    if target.is_some() {
        assert!(segments.values().all(|s| s.translation_final.is_some()), "untranslated captions: {segments:?}");
    }
    let mut sentences = std::collections::HashSet::new();
    for text in texts {
        for sentence in text.split(['.', '।', '!', '?']).map(str::trim).filter(|s| !s.is_empty()) {
            assert!(sentences.insert(sentence.to_lowercase()), "finished sentence shown twice: {sentence}");
        }
    }
}

#[test]
#[ignore = "needs SARVAM_API_KEY and costs money"]
fn sarvam_transcribes_hindi() { sarvam_captions(None); }

#[test]
#[ignore = "needs SARVAM_API_KEY and costs money"]
fn sarvam_translates_hindi_to_english() { sarvam_captions(Some("en")); }

#[test]
#[ignore = "needs SARVAM_API_KEY and costs money"]
fn sarvam_translates_hindi_to_tamil() { sarvam_captions(Some("ta")); }
