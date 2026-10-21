# doot-native

Live captions and translation for whatever plays on your Mac. The core is Rust and has no OS code. The Swift app captures system audio and shows source and translation events in its window. See `PLAN.md` for the full plan and `.env.example` for the CLI settings.

**Status:** Phases 1 and 2 passed their checks. Phase 3 live capture is implemented; its live acceptance check is pending a Deepgram key in the app's Keychain and macOS audio permission. Phase 4 overlay and Phase 5 hardening have not started.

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

In the window, enter your Deepgram key. Leave the target language empty for transcription only. For translation, enter a target language code, LLM key, base URL, and both model names. The Phase 1 choice is `gpt-6-luna` for both passes with reasoning effort `low`. Start saves keys to the login Keychain before running. Keys are never stored in preferences; the normal app does not load `.env`. Other settings persist in app preferences.

Select Start, allow Doot to record system audio when macOS asks, then play speech in another app. Capture uses a private Core Audio process tap, excludes Doot's own process, and does not record the microphone. The tap down-mixes to mono without muting playback. A C IOProc copies Float32 samples and hardware timestamps into a preallocated ring using lock-free atomics. A worker drains it and sends 50 ms chunks at the tap's actual sample rate through the existing `Engine.pushAudio` bridge. No Swift, Rust, allocation, locks, or logging run in the audio callback. No new library is required.

The capture ring has 64 slots of up to 4,096 frames, about 1 MiB. Overflow evicts the oldest ready audio. If the worker has already claimed the slot, the callback cannot wait; it drops the incoming chunk after two attempts. The worker also discards blocks older than 250 ms. The log reports dropped frames on Stop. Every 250 ms the worker checks the default output device and tap format; a changed device or sample rate rebuilds capture and clears pending audio. A missing device, unsupported format, or five seconds without callbacks ends the session with an explanation. Stop cancels feeding and releases the tap before stopping the engine. It does not wait for pending transcript or translation finals.

Event callbacks enter the main queue in order. The log shows callback numbers, segment IDs and translation revisions, and keeps the latest 1,000 events. The first source partial also logs its delay from the first captured sample with absolute amplitude at least `0.01`, or -40 dBFS. The measurement uses the hardware host timestamp, including any offset within the callback. This is an audible-onset proxy, not speech detection; music or other audio before speech makes the number unsuitable as a speech-latency measurement. Play isolated speech after the status says Listening for a useful check.

macOS requires `NSAudioCaptureUsageDescription`, which is included in the app's explicit `Info.plist`. If no audible audio arrives within eight seconds, the window suggests checking permission and playback. Silence alone cannot prove that permission was denied: Apple provides no public audio-tap permission preflight API. Use **Open audio permissions** to open Privacy & Security, then find **Screen & System Audio Recording** and enable Doot. Restart Doot after changing access. The button opens the Privacy & Security root; the exact pane title can differ across macOS versions.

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

## Test live system capture

First save your Deepgram key in Doot's window. The live test uses that Keychain item; it does not read `.env` or need an LLM key. Then run:

```sh
./scripts/test-live-capture.sh
```

This opt-in test runs in the Doot app, starts capture, plays `testdata/en.wav` with a separate `afplay` process, and requires a real source partial and measured delay through Deepgram. Allow Doot's system audio access if macOS asks. It ends after 45 seconds and makes no translation calls. Other system audio can also be captured during this check, so pause unrelated playback. It fails if the key is absent, capture fails, no source partial arrives, or the engine reports an error.

The normal `./scripts/test-macos.sh` runs the C buffer tests and nine Swift tests without provider calls. C tests cover FIFO order, timestamps, split callbacks, invalid buffers, overflow, and concurrent reading and writing. Swift tests cover format validation and onset timing as well as the existing event-order, Keychain, and window-layout checks. The WAV smoke test remains available through `./scripts/test-macos.sh --live`.

Phase 3 offline checks on 2026-10-21: the app built, all nine Swift tests passed, and the capture buffer passed normal and ThreadSanitizer checks. Window renderings were checked at 680×650 and 1000×1000 points in light and dark mode. The first live attempt stopped before capture or provider calls because no Deepgram key was saved in Keychain. No measured live delay is available yet. A video run, permission grant/revocation, headphone changes, and behavior on macOS 14.2 still need live checks. Signing settings and the existing bundle identifier are unchanged; repeated permission prompts across unsigned rebuilds remain unverified.

The capture implementation follows Apple's [Core Audio tap documentation](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps), [mono global tap initializer](https://developer.apple.com/documentation/coreaudio/catapdescription/init(monoglobaltapbutexcludeprocesses:)), and [audio permission guidance](https://developer.apple.com/forums/thread/756783), checked against the installed Core Audio headers. The tap functions are available from macOS 14.2; newer tap properties such as bundle-ID exclusions are not used.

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
