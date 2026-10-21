# Task: Build a macOS live system-audio captioning and translation app

## Goal
Build a macOS app that captures system audio (whatever is playing on the Mac), transcribes it in real time, optionally translates it, and shows live captions in a floating overlay. The core logic must be in Rust and be OS-independent, so a Windows frontend can be added later. The macOS UI and audio capture must be in Swift/SwiftUI.

## Hard constraints
- Wrapper only. Use existing ASR and LLM/MT services. Do NOT train, fine-tune, or host custom models.
- Cascade pipeline: streaming ASR -> text stabilizer -> translation. Direct speech translation may be added later behind the same traits. Do not build it now.
- Rust core contains NO macOS-specific code and NO UI code. Audio enters the core through exactly one method: `push_audio`.
- Target macOS 14.2+ (Apple Silicon first). Swift 5.9+/6, SwiftUI, Xcode project. Rust stable, tokio.
- Swift-Rust bridge: UniFFI, with the Rust crate built as an XCFramework consumed as a Swift package. Check the current UniFFI docs for exact attribute syntax and async support. Do not guess APIs.
- Verify every external API (Core Audio taps, ScreenCaptureKit, UniFFI, the ASR provider's streaming protocol, crate versions) against current documentation before using it. If something is uncertain, say so in the code comments and in your report. Do not invent function names.
- API keys go in the macOS Keychain. Never put keys in source, config files, or logs.

## Repo layout
```
/core            Rust workspace (library crate + a `cli` binary crate)
/macos           Xcode project (SwiftUI app)
/scripts         build scripts (build XCFramework, run tests)
/testdata        short WAV files in 2+ languages for tests
README.md        setup, permissions, architecture, known limits
```

## Core architecture (Rust)
Pipeline, each stage a tokio task joined by BOUNDED channels:

push_audio -> resample to 16 kHz mono f32 (`rubato`) -> VAD (Silero via `ort`, or a maintained VAD crate) -> `AsrProvider` -> stabilizer -> `Translator` -> events

Define these traits so providers are swappable:
- `AsrProvider`: opens a streaming session, accepts PCM, emits partial and final transcript events.
- `Translator`: takes finalized text, up to 3 previous sentences as context, source and target language, and an optional glossary. Returns translated text.
- `Vad`: speech/non-speech decisions over frames.

Default providers:
- ASR: one streaming cloud provider over WebSocket (Deepgram streaming is the default choice; confirm the current protocol in their docs). Include a mock `AsrProvider` that replays a WAV file with realistic partial/final timing, for tests.
- Translator: an LLM over HTTPS, with the model name configurable (never hardcoded). Prompt it to output only the translation, keep proper nouns, and use the context sentences for consistency.

Required behaviors:
1. Segment IDs: every caption segment has a stable `u64` ID. Partials and finals for the same segment share it, so the UI updates lines in place.
2. Stabilizer: show a source word only after two consecutive ASR hypotheses agree on it (LocalAgreement-2 style). Finals override partials.
3. Translate FINAL segments only in v1. Structure the code so partial-text translation can be added later.
4. Forced segment end: if a segment runs longer than a configurable limit (default 8 s), force a final.
5. Backpressure: if the ASR connection lags, drop the oldest audio. Never let queues grow without bound. Log a counter of dropped frames.
6. Reconnect with exponential backoff on ASR/WebSocket failure. Emit an `Error` event, keep running, and resume.
7. Source language is user-selectable or "auto". Target language is user-selectable or "none" (transcription only).

FFI surface (keep it this small):
```rust
enum CaptionEvent {
  SourcePartial { segment: u64, text: String },
  SourceFinal   { segment: u64, text: String },
  Translation   { segment: u64, text: String, is_final: bool },
  Status        { message: String },
  Error         { message: String },
}
trait CaptionListener { fn on_event(&self, event: CaptionEvent); }
struct Engine; // new(config, listener), push_audio(samples: Vec<f32>, sample_rate: u32), stop()
```

## macOS app (Swift)
- Menu bar app (`MenuBarExtra`, no Dock icon). Menu: start/stop, language pickers, settings, quit.
- System audio capture: use a Core Audio process tap (macOS 14.2+) as the primary method. Fall back to ScreenCaptureKit audio capture only if the tap is not workable, and explain why. Exclude the app's own audio. Feed Float32 PCM to `Engine.push_audio` in chunks of 20-100 ms. Handle device changes (headphones plugged in or out) without crashing.
- Permissions: detect missing permission, show a clear in-app explanation and a button that opens the right System Settings pane.
- Overlay: borderless `NSPanel` hosting SwiftUI, non-activating, floating level, click-through, visible on all Spaces and over full-screen apps. Show the translation in large text and the source in small text. Show at most 2-3 recent lines, fade out old ones. Settings for font size, opacity, position, and whether to show the source line.
- Settings window: provider API keys (stored in Keychain), source/target language, ASR and LLM model names, segment time limit, glossary text box.

## Phases (stop after each phase, run the checks, report results)
**Phase 1: Rust CLI.** `cli transcribe --wav file.wav --src en --dst de` runs the full pipeline on a WAV file and prints events with timestamps. Include unit tests for the stabilizer, segment forcing, and backpressure, plus an integration test that uses the mock ASR and a mock translator. Check: `cargo test` passes; CLI output for a testdata file looks correct.
**Phase 2: UniFFI + minimal Swift app.** Build the XCFramework via a script. Swift app with a "Start" button that feeds a WAV file into the engine and prints events in a text view. Check: events arrive on the Swift side in order.
**Phase 3: Live capture.** Replace the WAV feed with system audio capture. Check: play a video, see source transcript lines appear. Log the measured delay from speech to first partial text.
**Phase 4: Overlay + translation.** Add the overlay window, translation display, and settings. Check: end-to-end captions over a full-screen video.
**Phase 5: Hardening.** Reconnect behavior, permission flows, device changes, long-run test (30 min) with memory/CPU notes, README.

## Definition of done
- `scripts/` builds everything from a clean checkout with documented commands.
- Rust tests pass. No `unwrap()` on I/O or network paths.
- Metrics logged per segment: time to first partial, time to final, translation time, total delay.
- README lists known limitations and anything you could not verify.

## Rules for you, the agent
- Work phase by phase. Do not start a phase before the previous one passes its check.
- You cannot grant macOS permissions or hold my API keys. When you need me to do so, stop and tell me exactly what to do. Do not fake or stub live behavior and call it done.
- If a documented API differs from what you expected, follow the documentation and note the difference.
- Keep dependencies minimal and justify each non-obvious one in a comment or the README.
- Report honestly: what works, what you tested, what you did not test.

## Architecture

### 1. System layers

```
┌───────────────────────────── macOS APP (Swift / SwiftUI) ─────────────────────────────┐
│                                                                                       │
│  ┌──────────────────┐    ┌───────────────────┐    ┌─────────────────────────────┐     │
│  │  AudioCapture    │    │  MenuBar +        │    │  Overlay                    │     │
│  │  Core Audio tap  │    │  Settings window  │    │  CaptionStore (@Observable) │     │
│  │  (fallback: SCK) │    │  Keychain access  │    │  -> NSPanel + SwiftUI view  │     │
│  └────────┬─────────┘    └─────────┬─────────┘    └──────────────▲──────────────┘     │
│           │ Float32 PCM            │ Config                      │ CaptionEvent       │
│           │ 20-100 ms chunks       │ (langs, models, keys)       │ (main thread)      │
│  ┌────────▼────────────────────────▼─────────────────────────────┴──────────────┐     │
│  │  EngineBridge: owns Engine, implements CaptionListener                       │     │
│  └────────┬─────────────────────────────────────────────────────────▲───────────┘     │
└───────────┼──────────────────── UniFFI boundary ─────────────────────┼─────────────────┘
            │ push_audio(samples, sample_rate)                         │ on_event(CaptionEvent)
┌───────────▼──────────────────── RUST CORE (no OS code, no UI) ───────┼─────────────────┐
│                                                                                       │
│   Engine ──► Pipeline (tokio tasks, bounded channels) ──► event dispatcher            │
│                                                                                       │
│   Providers (traits):   AsrProvider    Translator    Vad                              │
│                                                                                       │
└───────────┬──────────────────────────────────────┬────────────────────────────────────┘
            │ WebSocket (streaming PCM)            │ HTTPS (LLM chat/completions)
   ┌────────▼─────────┐                   ┌────────▼─────────┐
   │  Cloud ASR       │                   │  LLM translator  │
   │  (e.g. Deepgram) │                   │  (configurable)  │
   └──────────────────┘                   └──────────────────┘
```

### 2. Rust core: pipeline internals

Each box is a tokio task. Each arrow is a BOUNDED channel (capacity noted).

```
push_audio()
    │  (non-blocking; if channel full -> drop OLDEST, increment dropped_frames)
    ▼
[ingest]  ──ch(64)──►  [resample]  ──ch(64)──►  [vad]  ──ch(64)──►  [asr_client]
 raw f32, any rate      -> 16 kHz mono f32        speech frames        WebSocket session
                        (rubato)                  + segment bounds     (reconnect w/ backoff)
                                                                            │
                                                              ASR events: partial / final
                                                                            │ ch(32)
                                                                            ▼
                                                                     [stabilizer]
                                                          LocalAgreement-2 on partials;
                                                          finals override; force-final
                                                          after max_segment_secs (8 s)
                                                                            │
                                       ┌────────────────────────────────────┤
                                       │ SourcePartial / SourceFinal        │ finals only (v1)
                                       ▼                                    ▼
                               [event dispatcher] ◄──ch(32)──  [translator]
                                       │                        context = last 3 final
                                       │                        sentences + glossary;
                                       ▼                        LLM call (HTTPS)
                              CaptionListener.on_event()
```

Rules that apply to every stage:
- Never block the audio-in path. Dropping old audio is better than adding delay.
- Every event carries a `segment: u64`. The segment ID is assigned once, when VAD opens a segment.
- Errors become `Error` events. A stage failure must not kill the pipeline.
- Each stage records timestamps, so per-segment metrics can be computed.

### 3. One segment, end to end

```mermaid
sequenceDiagram
    participant S as Swift app
    participant E as Rust Engine
    participant V as VAD
    participant A as ASR (cloud)
    participant T as Translator (LLM)
    participant O as Overlay

    S->>E: push_audio(chunk) x N
    E->>V: 16 kHz mono frames
    V->>A: speech frames (segment 17 opens)
    A-->>E: partial "hello wor"
    E-->>O: SourcePartial(17, "hello")      %% stabilizer holds back unstable words
    A-->>E: partial "hello world how"
    E-->>O: SourcePartial(17, "hello world")
    A-->>E: final "Hello world, how are you?"
    E-->>O: SourceFinal(17, "Hello world, how are you?")
    E->>T: translate(final, context[3], src, dst, glossary)
    T-->>E: "Hallo Welt, wie geht es dir?"
    E-->>O: Translation(17, text, is_final=true)
    Note over O: Updates line 17 in place using the segment ID
```

### 4. Segment lifecycle (state per segment ID)

```
Open ──► Partial* ──► Final ──► Translating ──► Translated ──► Faded out
  │         │                        │
  └─────────┴──► ForcedFinal         └──► TranslationFailed (show source only, emit Error)
        (time limit or VAD silence)
```

### 5. Platform seam (why Windows is easy later)

```
                        ┌─────────────────────────┐
  macOS shell (Swift)   │                         │   Windows shell (later)
  - Core Audio tap  ───►│   push_audio()          │◄─── - WASAPI loopback (Rust or C#)
  - NSPanel overlay ◄───│   CaptionListener       │───► - layered topmost window
  - Keychain            │   RUST CORE (unchanged) │     - Credential Manager
                        └─────────────────────────┘
```

Only these things change per platform: audio capture, overlay window, secret storage, and settings UI. The core and its tests stay the same.

### 6. Data contracts

| Boundary | Format |
|---|---|
| Swift -> Rust audio | `Vec<f32>`, mono or stereo down-mixed on the Swift side if cheap, plus the real `sample_rate` |
| Inside core after resample | 16 kHz, mono, f32 |
| Rust -> ASR provider | Whatever the provider requires (often 16-bit PCM), converted inside the provider module only |
| Rust -> Swift | `CaptionEvent` enum only. No shared mutable state across the FFI. |
| Threading | Swift listener callbacks arrive on a Rust thread. Hop to the main actor before touching UI state. |
