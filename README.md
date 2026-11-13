# doot-native

Live captions and translation for whatever plays on your Mac. The Swift app captures system audio and shows captions in a floating overlay. The Rust core sends the audio to one streaming voice model, Gemini Live, and turns its answers into captions. The core has no OS code.

**Status (2026-11-12):** The core was rewritten on this date. The earlier pipeline (voice detection → Deepgram → stabilizer → LLM translation) is gone. The core now does what the sibling `doot` app's gateway does for Gemini: it is an interface between the audio and the voice model. Rust and Swift unit tests pass. On 2026-11-12 the live tests passed against the real Gemini service: Spanish → English with Live Translate, English with Transcribe Live, and a WAV through the Swift bridge. Real system capture in the app has not been run with the new core; see [Known limits and unverified items](#known-limits-and-unverified-items). `PLAN.md` is the plan of the earlier pipeline and is kept for history only.

## Setup

1. Install Rust (stable).
2. `cp .env.example .env` and fill in `GEMINI_API_KEY`. `.env` is git-ignored. Only the CLI and the development tests read it; the app keeps its key in the Keychain.
3. `./scripts/make-testdata.sh` regenerates the test clips in `testdata/` (macOS `say`; the speech is synthetic, so latency and accuracy numbers are optimistic).

## Run the CLI

```sh
cd core && cargo build -p doot-cli
# from the repo root, so .env is found:
./core/target/debug/doot-cli transcribe --wav testdata/es.wav --src es --dst en
./core/target/debug/doot-cli transcribe --wav testdata/en.wav --src en               # transcription only
./core/target/debug/doot-cli transcribe --wav testdata/es.wav --dst en --history-dir /tmp/doot-history
./core/target/debug/doot-cli transcribe --wav talk.wav --src en --hint "Lex Fridman podcast" --reference talk.txt
```

The CLI sends the WAV in real time (not faster) and prints every event with a timestamp. At the end it prints the **erasure**: how many words were shown and then replaced, which is how much the captions flicker. With `--reference` (a text file with the correct captions) it also prints the **word error rate**: wrong, missing, and extra words per reference word, ignoring case and punctuation. Score transcription for accuracy; a translation reference only matches one valid wording, so its score is noisy. Use real recordings: the `say` clips are too clean to show differences. Provider calls cost money. `RUST_LOG=doot_core=debug` shows more.

## Test

```sh
./scripts/test.sh          # clippy (warnings denied) + unit tests, free and offline
./scripts/test.sh --live   # also the live tests: real Gemini Live, ~40 s, costs a little
```

The unit tests use a local fake of the Gemini service for the WebSocket protocol, plus one real TLS handshake attempt against a local socket. They do not prove that the real service accepts the same messages. The live tests do that, and they fail if a finished sentence is shown twice.

## Build and run the Mac app

The app targets Apple Silicon and macOS 14.2+. Install Xcode, stable Rust with the `aarch64-apple-darwin` target, and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then run:

```sh
./scripts/build-macos.sh
open macos/build/DerivedData/Build/Products/Debug/Doot.app
```

This builds `doot-ffi`, generates the Swift bindings, packages `DootFFI.xcframework`, generates the Xcode project from `macos/project.yml`, and builds the app. The local Swift package in `macos/DootCore` connects the generated bindings to the XCFramework. Binaries, bindings, and the Xcode project are generated and git-ignored. After the first build, `./scripts/build-macos.sh --skip-core` rebuilds only the Swift app. Rebuild the core after changing Rust code.

Open **Settings… → Setup** from Doot's menu bar icon and enter your Gemini API key. Start saves the key to the login Keychain before running. The key is never stored in preferences, and the normal app does not load `.env`. Choose the source language (or **Auto detect**) and, for translation, turn **Translate captions** on and choose the target language. **What's playing?** takes an optional show, film, or match name (up to 80 characters); Gemini gets it as a spelling hint at the start of each capture. With translation on, Doot uses Gemini Live Translate. With it off, Doot uses Gemini Transcribe Live. **Check Setup** checks local fields only. It does not authenticate the key or call the service. Gemini receives the system audio during capture, and usage is billed to your Google account.

Use the menu bar, the overlay's capture button, or **⌘⇧D** to start and stop. Hover over the overlay to reveal its language controls and resize grip. The overlay floats across Spaces and requests visibility over full-screen apps without activating Doot. Drag it to move it. **Enable Click-through** passes mouse events to the app underneath; use the menu bar to unlock it. Hiding the overlay or closing Settings does not stop capture. Doot has no Dock icon.

Captions update in place by segment ID. When translation is on, the target language stays in the main slot and the source stays in a smaller subtitle. A caption that is still open is drawn lighter; the finished caption uses the normal style. Repeated or lower revisions and updates after a final translation are ignored. The overlay retains at most three segments. Settled rows fade after ten seconds; pending rows are kept for up to thirty seconds. **Settings → Captions** controls text size, transparency, and the source line. **General** includes click-through and resetting the window position and size.

### History

**Settings → History** lists saved sessions, newest first. Search matches the session name, the language codes, and the caption text. Open a session to read it, rename it, copy its text, export it as TXT, SRT, or JSON, or delete it. **Save new caption sessions** is on by default; turn it off before a capture if you do not want a transcript. The setting applies to the next capture.

Sessions are stored on this Mac in `~/Library/Application Support/dev.doot.phase2/History`, one JSON Lines file per session. Raw audio is never saved. A session file appears with its first finished caption, and each finished caption is appended at once, so a crash loses at most the open caption. Stop waits up to 3 s for the last words of the open caption, then finishes and saves it. There is no automatic deletion.

### Capture

Select Start, allow Doot to record system audio when macOS asks, then play speech in another app. Capture uses a private Core Audio process tap, excludes Doot's own process, and does not record the microphone. The tap down-mixes to mono without muting playback. A C IOProc copies Float32 samples and hardware timestamps into a preallocated ring using lock-free atomics. A worker drains it and sends 50 ms chunks at the tap's actual sample rate through the `Engine.pushAudio` bridge. No Swift, Rust, allocation, locks, or logging run in the audio callback.

The capture ring has 64 slots of up to 4,096 frames, about 1 MiB. Overflow evicts the oldest ready audio. If the worker has already claimed the slot, the callback cannot wait; it drops the incoming chunk after two attempts. The worker also discards blocks older than 250 ms. The log reports dropped frames on Stop. Every 250 ms the worker checks the default output device and tap format; a changed device or sample rate rebuilds capture and clears pending audio. A missing device, unsupported format, or five seconds without callbacks ends the session with an explanation. Stop cancels feeding and releases the tap before stopping the engine.

Event callbacks pass through bounded Swift streams and are consumed in order on the main actor. A blocked UI can drop old display updates once its 128-event buffer is full; it never blocks audio capture. **Settings → Connection** shows callback numbers, segment IDs and translation revisions, and keeps the latest 1,000 log events. The first source text also logs its delay from the first captured sample with absolute amplitude at least `0.01`, or -40 dBFS. This is an audible-onset proxy, not speech detection; music or other audio before speech makes the number unsuitable as a speech-latency measurement.

macOS requires `NSAudioCaptureUsageDescription`, which is included in the app's explicit `Info.plist`. If no audible audio arrives within eight seconds, the window suggests checking permission and playback. Silence alone cannot prove that permission was denied: Apple provides no public audio-tap permission preflight API. Use **Open audio permissions** to open Privacy & Security, then find **Screen & System Audio Recording** and enable Doot. Restart Doot after changing access.

The build scripts disable bundle code signing for local checks and do not set a development team. Distribution assumes personal, development-signed use. Notarization is untested.

## Test the Swift app

```sh
./scripts/test-macos.sh                 # build + C buffer tests + Swift tests, no provider calls
./scripts/test-macos.sh --live          # also a real WAV through Gemini Live, using repo-root .env
SMOKE_DST_LANG=de ./scripts/test-macos.sh --live      # the same, with English → German translation
./scripts/test-live-capture.sh          # real system capture → Gemini; needs the key saved in Setup
./scripts/test-soak.sh                  # 30 minutes of real capture and translation; needs .env
```

The normal `./scripts/test-macos.sh` makes no provider calls. C tests cover the capture ring. Swift tests cover caption pairing, clipping, capture lifecycle, format validation, onset timing, event order, preferences, Keychain, and window layout. The three live commands call the real service and cost money. Pause other playback first: all system audio reaches Gemini during a capture check.

## Design in one paragraph

`Engine::push_audio` → resample to 16 kHz → Gemini Live WebSocket → caption events. The engine keeps one bounded queue on each side of the resampler; a full queue drops the oldest audio and counts it. Gemini does its own voice detection and ends an utterance after 700 ms of silence. Its answers arrive as small pieces of text; the core merges them into the caption so far, drops source-language sentences that leak into the translated stream, and sends a `Tentative` translation for every change. When the service ends the utterance, the core sends the source text and a `Final` translation and appends the caption to History. Continuous speech never reaches that silence, so a caption longer than 2.5 s is split at the first finished sentence. The engine reconnects with backoff after a failure. It reconnects without an error when the service announces its session time limit (the session is resumed with a handle) or when the session stops answering audible audio. After such a stall, the new session first gets up to 6 s of audio the old one never answered, so words near the cut are kept. On Stop with a caption open, the core sends 0.8 s of silence and the end of the audio, then waits until the caption text has not changed for 1 s (at most 3 s). Live, without the silence, Live Translate dropped the last word. A line that ends without a translation shows the original speech and a notice; the next translated line clears the notice. Transcription without translation uses Transcribe Live, which does not list 14 languages (for example Akan and Basque). The source list hides them while translation is off, and the core rejects them. A wrong key or model ends captions with one error. The provider sits behind a small trait (`SpeechProvider`), so another voice model can be added without changes to the engine.

The bridge uses the [UniFFI proc-macro API](https://mozilla.github.io/uniffi-rs/latest/proc_macro/index.html). `doot-core` stays free of UniFFI and OS code. The FFI layer validates the settings, audio input, and History arguments, and never logs the key. The build sets `CARGO_PROFILE_RELEASE_STRIP=none`: with this host's Xcode 27 linker, stripped release proc-macro libraries failed to load.

## Known limits and unverified items

- **Live checks so far use synthetic speech from WAV files only** (`./scripts/test.sh --live` and `./scripts/test-macos.sh --live` passed on 2026-11-12). Real system capture in the app, music, several speakers, and long sessions have not been run with the new core. The Gemini protocol code is a port of the sibling `doot` gateway (`services/gateway/src/speech/gemini/live.ts`). The model names (`gemini-3.5-live-translate-preview`, `gemini-3.5-transcribe-live`) come from that gateway; `GEMINI_MODEL` overrides them for the CLI and live tests, but the app has no model setting.
- The new Settings and History pages were built and unit-tested but not looked at on screen.
- Silence is sent to the service too, and the service bills it. There is no local voice detection now.
- Unanswered audio is replayed only after a stall, as in `doot`. After a lost connection it is not sent again, so words near that cut can be lost.
- Before the first answer on a connection, and in transcription-only mode, loudness stands in for speech. Fifteen seconds of music with no caption triggers a reconnect.
- With Live Translate, the source line and the translated line can end at different points, because Gemini sends the two streams separately. A source sentence can appear one caption early or late. `doot` behaves the same way.
- Finished text is removed from Gemini's repeated transcript by comparing letters and digits only. If Gemini changes a word in text that is already finished, that text is shown twice.
- Chinese, Japanese, Thai, and similar text is merged per character, without a word segmenter. Pieces of such captions are joined with spaces, as in `doot`.
- Sentence splitting uses simple rules for Latin, CJK, and Devanagari punctuation, not a full Unicode segmenter.
- The source-leak filter has word lists for English, Spanish, French, German, and Hindi only. For other pairs it does nothing.
- History times come from the time audio was sent, moved back by an estimated 1.5 s caption lag. SRT timings are approximate. History has no retention setting and no file or URL import.
- Not ported from `doot`: other providers, speaker colours, synced playback, Apple on-device processing, sound cues, and name learning. Name learning needs a text model, and the Live models accept only audio streaming; only Gemini Live models are used.
- Permission grant and revocation, physical headphones, sleep and wake, macOS 14.2, and long-run memory behaviour still need separate live checks with the new core.
