//! Live check for context learning: one real Gemini text call through the learner.
//! Needs `GEMINI_API_KEY` in the environment (a repo-root `.env` works). It costs a little.
//! `CONTEXT_MODEL` replaces the default text model. The call gets 20 s here, not the 1.5 s of the app,
//! so the check shows what the model says even when it is slow.
//! Run with: cargo test -p doot-core --test context_live -- --ignored --nocapture

use doot_core::Secret;
use doot_core::context::{GeminiText, TextError, TextModel, spawn_with_deadline};
use std::time::{Duration, Instant};

/// Passes calls to `GeminiText` and prints how long they took and what came back
/// (the reply text or the error; neither holds the key).
struct Logged(GeminiText);

/// Prints when the learner's 1.5 s deadline cancels a call before it ends.
struct CutShort(Option<Instant>);

impl Drop for CutShort {
    fn drop(&mut self) {
        if let Some(start) = self.0 {
            println!("call cancelled after {:?}", start.elapsed());
        }
    }
}

impl TextModel for Logged {
    async fn generate(&self, system: &str, prompt: &str) -> Result<String, TextError> {
        let mut guard = CutShort(Some(Instant::now()));
        let result = self.0.generate(system, prompt).await;
        println!("call took {:?}: {result:?}", guard.0.take().unwrap().elapsed());
        result
    }
}

#[tokio::test]
#[ignore = "calls the real Gemini API"]
async fn the_learner_fixes_a_misspelled_name_with_the_real_model() {
    let _ = dotenvy::dotenv();
    let key = std::env::var("GEMINI_API_KEY").expect("set GEMINI_API_KEY (a repo-root .env works)");
    let mut model = GeminiText::new(Secret::new(key));
    if let Ok(name) = std::env::var("CONTEXT_MODEL") {
        model = model.with_endpoint(format!("https://generativelanguage.googleapis.com/v1beta/models/{name}:generateContent"));
    }
    let (handle, mut learned) = spawn_with_deadline(Logged(model), "", "en", Duration::from_secs(20));
    handle.note_final("", "Kilian Embappe scores again for Real Madrid.");
    handle.note_final("", "That is his second goal tonight, and Embappe is on fire.");

    tokio::time::timeout(Duration::from_secs(25), learned.changed())
        .await
        .expect("nothing learned within 25 s (see the call line above)")
        .expect("the learner stopped");
    let learned = learned.borrow().clone();
    println!("title: {:?}", learned.title);
    println!("names: {:?}", learned.names);
    println!("applied: {}", learned.apply("Kilian Embappe scores again for Real Madrid."));
    assert!(learned.names.iter().any(|n| n.heard.contains("embappe")), "expected a fix for Embappe: {learned:?}");
}
