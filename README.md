# doot-native

Live captions and translation for whatever plays on your Mac. The core is Rust and has no OS code. The Swift app currently runs the pipeline on WAV files. Live system audio and the overlay come in later phases. See `PLAN.md` for the full plan and `.env.example` for the CLI settings.

**Status:** Phases 1 and 2 are implemented: Rust core and CLI, UniFFI, an XCFramework, and a SwiftUI WAV test app. Phases 3–5 (live capture, overlay, hardening) have not started.

## Setup

1. Install Rust (stable). The first build downloads ONNX Runtime (for the Silero VAD), so it needs network.
2. `cp .env.example .env` and fill in `DEEPGRAM_API_KEY` and `LLM_API_KEY` (or `OPENAI_API_KEY`). `.env` is git-ignored.
3. `./scripts/make-testdata.sh` regenerates the test clips in `testdata/` (macOS `say`; the speech is synthetic, so latency and accuracy numbers are optimistic).

## Run

```sh
cd core && cargo build -p doot-cli
# from the repo root, so .env is found:
./core/target/debug/doot-cli transcribe --wav testdata/en.wav --src en --dst de
./core/target/debug/doot-cli transcribe --wav testdata/en.wav --src en --dst none   # transcription only
```

The CLI sends the WAV in real time (not faster), prints every event with a timestamp, and logs per-segment metrics. Use `--no-partials` to turn partial translation off. `RUST_LOG=doot_core=debug,doot_core::deepgram=trace` shows VAD gate events and raw ASR messages (this includes transcript text).

## Test

```sh
./scripts/test.sh          # clippy (warnings denied) + unit tests, free and offline
./scripts/test.sh --live   # also the live tests: real Deepgram + LLM, ~20 s, costs a little
```

## Build and run the Mac app

The app targets Apple Silicon and macOS 14.2+. Install Xcode, stable Rust with the `aarch64-apple-darwin` target, and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then run:

```sh
./scripts/build-macos.sh
open macos/build/DerivedData/Build/Products/Debug/Doot.app
```

This builds `doot-ffi`, generates the Swift bindings, packages `DootFFI.xcframework`, generates the Xcode project from `macos/project.yml`, and builds the app. The local Swift package in `macos/DootCore` connects the generated bindings to the XCFramework. Binaries, bindings, and the Xcode project are generated and git-ignored. After the first build, `./scripts/build-macos.sh --skip-core` rebuilds only the Swift app. Rebuild the core after changing Rust code.

In the window, enter your Deepgram key and use the bundled `en.wav`, or choose another WAV. Leave the target language empty for transcription only. For translation, enter a target language code, LLM key, base URL, and both model names. The Phase 1 choice is `gpt-6-luna` for both passes with reasoning effort `low`. Start saves keys to the login Keychain before running. Keys are never stored in preferences; the normal app does not load `.env`. Other settings persist in app preferences. No microphone or system-audio permission is needed for WAV input.

Start waits for the ASR connection, reads Float32 audio with AVFoundation, down-mixes channels, and sends 50 ms chunks at real-time speed. Two seconds of silence close the VAD gate. It then waits up to 45 seconds for final events. Stop cancels feeding, then shuts the engine down on a worker thread. Event callbacks enter the main queue in order. The log shows callback numbers, segment IDs and translation revisions, and keeps the latest 1,000 events. Any engine error or event-order violation makes this test run fail, even if a reconnect later recovers.

The build scripts disable bundle code signing for local checks and do not set a development team. Distribution assumes personal, development-signed use. Notarization is untested.

## Test the Swift bridge

```sh
./scripts/test-macos.sh                 # build + Swift tests, no provider calls
./scripts/test-macos.sh --live          # also real Deepgram, using repo-root .env
# Real translation through the Swift bridge, using the existing .env keys:
SMOKE_DST_LANG=de LLM_TENTATIVE_MODEL=gpt-6-luna LLM_FINAL_MODEL=gpt-6-luna \
  LLM_REASONING_EFFORT=low ./scripts/test-macos.sh --live
```

The development-only `DootSmoke` executable shares the app's WAV feeder and listener. Its live check requires source finals for every opened segment, final translations when enabled, increasing revisions, preserved committed text, no updates after final, and no engine errors. Provider calls cost money. Only this development executable loads credentials from the test script's environment.

Phase 2 checks on 2026-10-21: Rust Clippy and 47 unit tests passed. All 6 Swift tests passed, including a Keychain round trip and native layout renderings in light and dark mode at 680×650 and 1000×1000 points. The app built and launched with Xcode 27.1 and Swift 6.4 in Swift 5.9 mode. A build from a separate source copy without existing build output also passed. A real English-to-German WAV run returned 19 ordered events across two segments, including partial, committed and final translations. ONNX Runtime's `OrtGetApiBase` is defined inside the XCFramework's static library, and the live run exercised Silero successfully. No VAD replacement was needed. Synthetic speech gives optimistic accuracy and latency results.

The build sets `CARGO_PROFILE_RELEASE_STRIP=none`. With this host's Xcode 27 linker, stripped release proc-macro libraries failed to load with a malformed `LINKEDIT` error. ONNX Runtime still comes from the prebuilt download selected by `ort-sys`, so the first build needs network access. macOS 14.2 is the deployment target; runtime behavior was checked on macOS 27.0.1, not on a 14.2 machine.

The bridge uses the current [UniFFI proc-macro API](https://mozilla.github.io/uniffi-rs/latest/proc_macro/index.html), [remote enums](https://mozilla.github.io/uniffi-rs/latest/types/remote_ext_types.html), and [Swift bindings](https://mozilla.github.io/uniffi-rs/latest/swift/overview.html). `doot-core` stays free of UniFFI and OS code. The separate bindgen package keeps CLI generation dependencies out of the static library. The FFI settings use the core defaults for other tunables and validate keys, model names, URLs and audio input without logging secrets. Swift settings contain keys in memory and must never be printed.

## Design in one paragraph

`Engine::push_audio` → resample to 16 kHz → Silero VAD gate (pre-roll, hangover) → Deepgram WebSocket → stabilizer (a word shows after two agreeing hypotheses) → translation stage → `CaptionEvent`s. The translation stage translates the stable source while the speaker talks (`Tentative`), freezes text at clause boundaries or pauses (`Committed`), and re-translates the whole sentence at the end (`Final`). Each translation event has a `revision` that grows by one. Every queue is bounded; the audio queues drop the oldest audio and count it.

## Known limits and unverified items (Phase 1)

- Languages without spaces (Chinese, Japanese) only stabilize when a whole hypothesis repeats: words are split on whitespace.
- Deepgram sends interim results about once per second, so the two-hypothesis stabilizer adds up to about 1 s before a word shows. A one-hypothesis mode would be faster but less stable.
- LLM calls take about 1 s (measured; all models tried were similar), so translation trails the source by about that much.
- A forced segment end (8 s without an ASR final) can cut a sentence. The final pass then translates a fragment.
- `source = auto` maps to Deepgram `language=multi`, which covers only some languages. Not tested.
- Not yet tested: reconnect after a connection drops mid-session (only the connect-failure path was run), pause-based commit with real audio (the test speech has no pauses of 350 ms or more; it is unit-tested), engine-level backpressure with a stalled ASR (the queue is unit-tested).
- The ASR-minutes spend cap is not implemented yet (the LLM calls-per-minute cap is).
- `voice_activity_detector` pins `ort` 2.0.0-rc.10, a pre-release, and has `unwrap`s inside the crate. Static XCFramework linkage and a live Swift run passed in Phase 2.
