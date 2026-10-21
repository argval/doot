//! doot-core: OS-independent live caption engine.
//! Audio goes in through `Engine::push_audio`; `CaptionEvent`s come out through
//! a `CaptionListener`. No macOS code, no UI code.

pub mod audio;
pub mod captions;
pub mod config;
pub mod deepgram;
pub mod engine;
pub mod event;
pub mod gate;
pub mod openai;
pub mod queue;
pub mod stabilizer;
pub mod traits;
pub mod util;

pub use config::{EngineConfig, Secret};
pub use engine::{Engine, EngineError};
pub use event::{CaptionEvent, CaptionListener, TranslationStatus};
