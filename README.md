# doot-native

Live captions and translation for whatever plays on your Mac. The core is Rust and has no OS code. The Mac app (Swift, later phases) captures audio and draws the overlay. See `PLAN.md` for the full plan and `.env.example` for the settings.

**Status:** Phase 1 (Rust core + CLI) is done. Phases 2–5 (UniFFI, Swift app, live capture, overlay, hardening) are not started.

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
- `voice_activity_detector` pins `ort` 2.0.0-rc.10, a pre-release, and has `unwrap`s inside the crate. Whether ONNX Runtime links into the XCFramework is checked in Phase 2.
