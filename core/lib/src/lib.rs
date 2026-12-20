//! doot-core: OS-independent live caption engine.
//! Audio goes in through `Engine::push_audio`; `CaptionEvent`s come out through
//! a `CaptionListener`. No macOS code, no UI code.

pub mod audio;
pub mod captions;
pub mod cascade;
pub mod config;
pub mod context;
pub mod engine;
pub mod event;
pub mod gemini;
pub mod history;
mod http;
mod lag;
pub mod hosted;
pub mod openai;
pub mod provider;
pub mod queue;
pub mod relay;
pub mod sarvam;
mod speakers;
pub mod text;

pub use config::{EngineConfig, Secret};
pub use engine::{CONNECTED, Engine, EngineError};
pub use event::{AccountProblem, CaptionEvent, CaptionListener, TranslationStatus};
