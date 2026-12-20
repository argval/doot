# Doot

<!-- TODO: add screenshot/GIF of caption overlay -->

Live captions and translation for whatever plays on your Mac. Doot captures
system audio — a film, a match, a podcast, a call — and shows captions in a
floating overlay, so you can follow speech in a language you don't speak, or
read along when listening is hard. It is built for people who want captions
for any app's audio, not just the apps that ship their own.

**Status:** experimental and under development. Cloud captions run through a
Doot account and relay server (the production server does not exist yet, so
the app defaults to a local server — see [Build and run](#build-and-run));
the Apple on-device route needs no account. Known limits and unverified
items are recorded in the [development log](docs/DEVLOG.md#known-limits-and-unverified-items).

## Features

- **Floating caption overlay** that stays over other apps, including
  full-screen ones, with adjustable text size and transparency and an
  optional click-through mode.
- **Three caption routes:**
  - **Gemini Live** — transcription (Transcribe Live) and translation
    (Live Translate) as one streaming voice model.
  - **Sarvam** — English and 22 Indian languages, with auto-detect;
    translation into English or another Indian language.
  - **Apple on-device (experimental)** — speech recognition and translation
    run on the Mac (macOS 26+); no account, no network, no audio leaves
    the machine.
- **Choice of audio source:** all system audio, a single app's audio, or
  the microphone for speech in the room.
- **Live text** keeps source words stable once two updates agree. A translation
  draft can change in full as the speaker adds context. New speech can appear
  while Doot finishes translating an earlier line.
- **Settings → Connection** shows [timing diagnostics](docs/DEVLOG.md#reading-the-timing-diagnostics)
  for audio capture, network sends, speech recognition, translation, speaker
  labels and the overlay.
- **Name learning and glossary:** Doot learns proper names from the captions
  (e.g. fixing "Kilian Embappe" to "Kylian Mbappé") and applies your own
  list of names and terms from the first connection.
- **Speaker labels (optional)** use a downloadable on-device model. Captions appear
  immediately. When speaker data arrives, Doot can separate replies, mark overlapping
  voices and show speaker numbers in the overlay and History.
- **Sound cues:** optional `[applause]`, `[laughter]`, and `[music]`
  captions, detected on the Mac.
- **History:** sessions are saved locally, searchable, and exportable as
  TXT, SRT, WebVTT, or JSON, with configurable retention.
- **Import:** drop in a local audio/video file or paste a direct HTTPS link
  and get subtitles (SRT/WebVTT) out.
- **Pause/resume, a silence gate** that stops sending (and billing) audio
  during quiet stretches, and session usage limits.
- **Evaluation CLI:** `bench` runs clips through each provider and reports
  word error rate against reference text, caption lag, timing offset
  against reference subtitles, and "erasure" — how many shown words were
  later replaced, i.e. how much the captions flicker.

## How it works

Doot is a Swift (SwiftUI) macOS app with a Rust core:

- **Swift app (`macos/`)** — captures audio with a private Core Audio
  process tap (all system audio, one app, or the microphone), draws the
  overlay, and owns settings and History UI. No Swift, allocation, or
  logging runs in the audio callback; samples move through a lock-free
  ring buffer.
- **Rust core (`core/`)** — resamples audio to 16 kHz, talks to the speech
  providers over WebSockets, merges streaming partials into captions with
  segment IDs, emits overlay events, and writes History. The core has no
  OS code; providers sit behind a small `SpeechProvider` trait, so another
  voice model can be added without changes to the engine. The Swift side
  talks to it through a UniFFI bridge (`doot-ffi`).
- **Caption routes** — Gemini Live and Sarvam (Saaras) are cloud routes;
  in the app they go through the **Doot relay server** (`server/`), which
  holds the provider keys, counts plan minutes, and never exposes keys to
  the app. The Apple route feeds finished text into the same core engine
  locally, so overlay and History behave identically.
- **Name learning** runs beside the caption pipeline: a Gemini text model
  periodically corrects proper names from recent captions, and the learned
  names are fed back into the speech service's spelling prompt.

The full design record — capture details, provider quirks, checks run, and
known limits — is in [docs/DEVLOG.md](docs/DEVLOG.md).

## Build and run

The app targets Apple Silicon and macOS 14.2+. Install Xcode, stable Rust
with the `aarch64-apple-darwin` target, and
[XcodeGen](https://github.com/yonaskolb/XcodeGen), then:

```sh
git clone https://github.com/argval/doot.git
cd doot
./scripts/build-macos.sh
open macos/build/DerivedData/Build/Products/Debug/Doot.app
```

This builds the Rust core, generates the Swift bindings and Xcode project,
and builds the app. After the first build,
`./scripts/build-macos.sh --skip-core` rebuilds only the Swift app.

Cloud captions in the app need a Doot account; the app defaults to a local
server (`http://localhost:8787`) because the production server does not
exist yet. For local development with real cloud captions — no Google
sign-in or payments — copy `.env.example` to `.env`, set at least one of
`GEMINI_API_KEY`, `SARVAM_API_KEY`, or `OPENAI_API_KEY`, install Bun 1.4+,
and run:

```sh
./scripts/dev.sh   # build Rust and Swift, start the local relay, open Doot
```

Provider keys stay in the server process. Starting captions, importing
audio, or learning names calls real providers and can cost money. The
Apple on-device route needs none of this.

### CLI

The Rust core also builds a CLI that transcribes WAV files in real time
through each provider — useful for comparing services:

```sh
cd core && cargo build -p doot-cli
cd ..
./core/target/debug/doot-cli transcribe --wav testdata/es.wav --src es --dst en
./core/target/debug/doot-cli transcribe --wav testdata/hi.wav --src hi --dst en --provider sarvam
./core/target/debug/doot-cli bench --dir clips/ --providers gemini,sarvam --src hi --out table.md
```

The CLI reads provider keys from the repo-root `.env`. Every `transcribe`
or `bench` run calls the real services and costs money. See the
[development log](docs/DEVLOG.md#run-the-cli) for flags, reference files,
and relay mode.

### Tests

```sh
./scripts/test.sh          # Rust clippy (warnings denied) + unit tests, offline
./scripts/test-macos.sh    # build + Swift tests, no provider calls
./scripts/test-server.sh   # server type check and tests
```

Live variants (`--live`) call the real services and cost a little; see the
development log.

## Development log

[docs/DEVLOG.md](docs/DEVLOG.md) is the project's development log, formerly
the README: setup details, per-feature notes, design decisions, live checks
run, and known limits and unverified items.

## Licence

MIT — see [LICENSE](LICENSE).
