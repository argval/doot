# doot-native

Live captions and translation for whatever plays on your Mac. The Swift app captures system audio and shows captions in a floating overlay. Choose Gemini Live or the experimental Apple on-device route. The Rust core gives captions segment IDs, sends overlay events, and saves History. The core has no OS code.

**Status (2026-11-13):** The core was rewritten on 2026-11-12. The earlier pipeline (voice detection → Deepgram → stabilizer → LLM translation) is gone. Gemini now uses one streaming voice model. This branch adds Apple on-device speech and translation, sound cues, and local file import with subtitle export. It also adds a silence gate, pause and resume, usage and session limits, model fields, History retention, a sample caption preview, and caption lag percentiles. Offline Rust and Swift tests cover the new logic. Real Gemini WAV checks from 2026-11-12 and a silence-gate check from 2026-11-13 are described below. Apple recognition and translation, import with real speech services, and sound cue accuracy remain unverified. See [Known limits and unverified items](#known-limits-and-unverified-items). On 2026-11-14 this branch added a Sarvam route for English and Indian languages, name learning with a Gemini text model, and import from an HTTPS link. See [Sarvam captions](#sarvam-captions-indian-languages) and [Name learning](#name-learning). `PLAN.md` describes the earlier pipeline and is kept for history only.

## Setup

1. Install Rust (stable).
2. `cp .env.example .env` and fill in `GEMINI_API_KEY` (and `SARVAM_API_KEY` for the Sarvam CLI and live tests). `.env` is git-ignored. Only the CLI and the development tests read it; the app keeps its key in the Keychain.
3. `./scripts/make-testdata.sh` regenerates the test clips in `testdata/` (macOS `say`; the speech is synthetic, so latency and accuracy numbers are optimistic).

## Run the CLI

```sh
cd core && cargo build -p doot-cli
# from the repo root, so .env is found:
./core/target/debug/doot-cli transcribe --wav testdata/es.wav --src es --dst en
./core/target/debug/doot-cli transcribe --wav testdata/en.wav --src en               # transcription only
./core/target/debug/doot-cli transcribe --wav testdata/es.wav --dst en --history-dir /tmp/doot-history
./core/target/debug/doot-cli transcribe --wav talk.wav --src en --hint "Lex Fridman podcast" --reference talk.txt
./core/target/debug/doot-cli transcribe --wav testdata/es.wav --src es --dst en --provider openai   # compare with OpenAI
./core/target/debug/doot-cli transcribe --wav testdata/hi.wav --src hi --dst en --provider sarvam   # Sarvam (Indian languages)
```

The CLI sends the WAV in real time (not faster) and prints every event with a timestamp. At the end it prints the **erasure**: how many words were shown and then replaced, which is how much the captions flicker. With `--reference` (a text file with the correct captions) it also prints the **word error rate**: wrong, missing, and extra words per reference word, ignoring case and punctuation. Score transcription for accuracy; a translation reference only matches one valid wording, so its score is noisy. Use real recordings: the `say` clips are too clean to show differences. Provider calls cost money. `RUST_LOG=doot_core=debug` shows more; `RUST_LOG=doot_core=trace` also prints every raw Gemini message, including speech-detection times.

## Test

```sh
./scripts/test.sh          # clippy (warnings denied) + unit tests, free and offline
./scripts/test.sh --live   # also the live tests: real Gemini Live and OpenAI Realtime, ~60 s, costs a little
```

The unit tests use a local fake of the Gemini service for the WebSocket protocol, plus one real TLS handshake attempt against a local socket. They do not prove that the real service accepts the same messages. The live tests do that, and they fail if a finished sentence is shown twice.

## Build and run the Mac app

The app targets Apple Silicon and macOS 14.2+. Install Xcode, stable Rust with the `aarch64-apple-darwin` target, and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then run:

```sh
./scripts/build-macos.sh
open macos/build/DerivedData/Build/Products/Debug/Doot.app
```

This builds `doot-ffi`, generates the Swift bindings, packages `DootFFI.xcframework`, generates the Xcode project from `macos/project.yml`, and builds the app. The local Swift package in `macos/DootCore` connects the generated bindings to the XCFramework. Binaries, bindings, and the Xcode project are generated and git-ignored. After the first build, `./scripts/build-macos.sh --skip-core` rebuilds only the Swift app. Rebuild the core after changing Rust code.

Open **Settings… → Setup** from Doot's menu bar icon and enter your Gemini API key. Start saves the key to the login Keychain before running. The key is never stored in preferences, and the normal app does not load `.env`. Choose the source language (or **Auto detect**) and, for translation, turn **Translate captions** on and choose the target language. **What's playing?** takes an optional show, film, or match name (up to 80 characters); Gemini gets it as a spelling hint at the start of each capture. Under **Advanced** (closed by default) you can type a model name for Live Translate and one for Transcribe Live. An empty field means the default model. Doot sends the Live Translate name when translation is on, and the Transcribe Live name when it is off. Preview model names change, so leave the fields empty unless Google renames a model. A name of more than 100 characters is cut. If the service rejects a name, the overlay shows the engine's message and a Settings button. The fields are locked while capture or import runs and apply to the next session. **Preview Sample Captions** (Setup) plays a short scripted run in the overlay. It uses no key, no audio, and no engine, and it saves nothing. It follows the translation setting and cannot be paused. On the Gemini route, translation uses Live Translate. Transcription uses Transcribe Live. **Check Setup** checks local fields only. It does not authenticate the key or call the service. Gemini receives the system audio during capture, and usage is billed to your Google account.

### Apple on-device captions

In **Setup → Advanced → Speech**, choose **Apple · On-device · Experimental**. This route needs macOS 26 or later and an explicit source language. It has no Auto detect. Choose installed speech and translation languages, or use **Download Apple Languages** in Setup to download them. Only that button requests downloads. Capture and import never download assets and never fall back to Gemini. A missing or unsupported language shows an error with a Settings recovery.

Apple speech recognition and translation run on this Mac. No audio or caption text leaves the Mac. No key is needed and nothing is billed. Session usage stays at 0; any earlier Gemini monthly total stays visible and does not grow. The silence gate and session limit apply only to Gemini.

Use the menu bar, the overlay's capture button, or **⌘⇧D** to start and stop. **Pause Captions** (menu bar item and a button next to the overlay's capture button) appears while a capture runs. Pause finishes and saves the open caption, then Doot sends no audio until you choose **Resume Captions**. The overlay says "Paused · no audio is sent". The capture of system audio keeps running, but the core drops that audio. Settings stay locked, History keeps one session, and Stop works from the paused state. While paused, Doot shows no "only silence is arriving" warning and takes no caption lag samples. Hover over the overlay to reveal its language controls and resize grip. The overlay floats across Spaces and requests visibility over full-screen apps without activating Doot. Drag it to move it. **Enable Click-through** passes mouse events to the app underneath; use the menu bar to unlock it. Hiding the overlay or closing Settings does not stop capture. Doot has no Dock icon.

Captions update in place by segment ID. When translation is on, the target language stays in the main slot and the source stays in a smaller subtitle. A caption that is still open is drawn lighter; the finished caption uses the normal style. Repeated or lower revisions and updates after a final translation are ignored. The overlay retains at most three segments. Settled rows fade after ten seconds; pending rows are kept for up to thirty seconds. **Settings → Captions** controls text size, transparency, and the source line. **Caption applause, laughter, and music** adds `[applause]`, `[laughter]`, and `[music]` on both speech routes, including imports. It runs on this Mac and is off by default. It is experimental and can be wrong on mixed audio. The setting applies to the next session. **General** includes click-through and resetting the window position and size.

### Sarvam captions (Indian languages)

In **Setup → Advanced → Speech**, choose **Sarvam · Indian languages**, then enter a Sarvam API key in Setup. Sarvam recognizes English and 22 Indian languages, and **Auto detect**. The language lists show only those languages, and translation targets are English or an Indian language. For another target, such as Hindi → French, use Gemini.

- **Transcription:** Sarvam's Saaras model (`saaras:v4`) sends live text, then a final line when the speaker pauses for about 0.5 s.
- **Into English:** Saaras translates the speech itself. The live line shows the original speech; the finished line shows the English translation.
- **Into another Indian language:** each finished line goes to Sarvam's text translation (`mayura:v1` for English and the 10 main Indian languages, else `sarvam-translate:v1`). The translated line appears about 0.5 to 1 s after the speaker pauses. A new live line waits until the line before it is translated, so lines stay in order. A failed or late translation (more than 4 s) shows the original speech and a notice.

Sarvam receives the system audio and, for other targets, the recognized text. Usage is billed to your Sarvam account. The silence gate, pause, session limit, usage meter, History, and import work as on the Gemini route. The usage meter adds Gemini and Sarvam audio into one monthly total. The Advanced model fields are Gemini models, so Sarvam always uses its default model.

### Name learning

**Setup → Spelling help → Learn names from captions** is on by default and needs a Gemini API key. Without a key it is off. It is off on the Apple route. After two finished lines (or one line of at least 24 characters), and then on the next finished line after 6 more lines or 8 s, the core sends the last 12 captions (and the original speech lines when translating) and your **What's playing?** hint to `gemini-3.5-flash`. The model names the show and corrects proper names, for example "Kilian Embappe" → "Kylian Mbappé". The core then:

- replaces the misheard names in later captions before they are shown and saved, and
- sends the show name and the names to the speech service. Sarvam uses them from the next utterance. Gemini Live uses them on its next new connection, not on a resumed one.

A call that fails, times out (5 s), or is rate limited is skipped, and captions continue. On the Sarvam route, name learning sends caption text to Google, billed to your Google account. Doot keeps at most 48 names per session.

### Usage and cost

**Settings → Connection → Usage** shows how much audio Doot sent to Gemini, because Gemini bills the audio that is sent. **Sent this session** updates about once a second while a capture runs. **Sent this month** adds every Gemini capture and import of the calendar month. It is kept in this Mac's preferences, survives a restart, and starts again at 0 in a new month. It does not read History.

- **Cost per minute** is empty by default. Doot does not know any Gemini price and shows no cost until you type a number, for example from your Google bill. Then both figures show an estimate: minutes sent times your number. It is an estimate, not a bill.
- **Pause after** (Off, 15, 30, 60, or 120 minutes) pauses a capture or Gemini import when that much audio has been sent in the session. This uses the same path as the pause button. The overlay says "Session limit reached (30 min). Resume to continue." **Resume** allows another full interval. The limit applies to the next capture or import. The check runs about once a second, so a capture can send up to a second more than the limit.
- **Stop sending audio during silence** is on by default. After about 2 s of very quiet audio (below an RMS level of 0.002, about -54 dBFS) the core stops sending audio, and it sends again when sound returns. The core code calls its threshold values untuned guesses. Captions resume with the sound. It applies to the next capture.

### History

**Settings → History** lists saved sessions, newest first. Search matches the session name, the language codes, and the caption text. Open a session to read it, rename it, copy its text, export it as TXT, SRT, WebVTT (VTT), or JSON, or delete it. **Save new caption sessions** is on by default; turn it off before a capture if you do not want a transcript. The setting applies to the next capture. **Keep sessions** chooses how long sessions stay: Keep until deleted (default), 7, 30, or 90 days. Doot deletes older sessions when it starts and when you change the setting, off the main thread, and then reloads the list. Choosing a shorter period asks first ("Sessions older than 7 days will be deleted. This cannot be undone."); Cancel keeps the old choice. A failed delete shows an error on the History page.

Sessions are stored on this Mac in `~/Library/Application Support/dev.doot.phase2/History`, one JSON Lines file per session. Raw audio is never saved. A session file appears with its first finished caption, and each finished caption is appended at once, so a crash loses at most the open caption. Gemini Stop waits up to 3 s for the last words of the open caption, then finishes and saves it. Apple drains speech and translation with bounded waits; a timeout can lose the last words. Deletion is automatic only when you choose a retention period.

### Import a local file or link

Open **Settings → History → Choose audio or video…**, or drop one local audio or video file onto the caption overlay. Click-through must be off for the overlay to receive drops. Files must have a readable, unprotected audio track.

To import from a link, paste a direct HTTPS link to one audio or video file in **History** and press **Make subtitles**. You can also drag one link from a browser onto the overlay. Doot downloads the file first. History and the overlay show "Downloading <name>…" with the bytes received, and **Cancel import** stops the download. Then the file goes through the same import as a local file, and Doot deletes the downloaded copy when the import ends. Doot refuses a link before it uses the network when it is not `https`, has a user name or password, or points at `localhost`, a `.local` name, or a numeric address. A download stops at 512 MB. Doot refuses every redirect, so use the final file link, or download the file yourself and drop it here. A link that opens a webpage is refused.

**Save new caption sessions** must be on. If it is off, Doot explains how to turn it on in History. Import uses the current languages and speech route. Capture, sample preview, and import each run alone. Languages and the route stay locked until import ends.

- **Apple:** runs on this Mac, needs installed language assets, and has no service charge. It can run faster than playback. Caption times use file positions.
- **Gemini:** asks for confirmation before starting. The alert shows the file duration and explains that Gemini receives and bills that audio. Import sends at playback speed, so it takes about as long as the file, plus setup and final captions. Usage counts the audio sent. Caption times use the core's sent-audio clock and are approximate, especially after a pause.

The overlay and History page show the file name and progress. **Pause Captions**, **Resume Captions**, and Gemini's **Pause after** limit make the reader wait; it does not read ahead or discard paused file audio. **Cancel import** releases the file and keeps captions made so far in History as a normal session. It does not delete them.

At the end, Doot flushes the last words, saves the session, and offers **Save subtitles**. SubRip (SRT) is the default; the format control also offers WebVTT (VTT). Cancelling Save keeps History. If there is no transcript, Doot says so and opens no save panel. If the new session cannot be identified safely, export it from History instead.

### Capture

Select Start, allow Doot to record system audio when macOS asks, then play speech in another app. Capture uses a private Core Audio process tap, excludes Doot's own process, and does not record the microphone. The tap down-mixes to mono without muting playback. A C IOProc copies Float32 samples and hardware timestamps into a preallocated ring using lock-free atomics. A worker drains it and sends 50 ms chunks at the tap's actual sample rate to the chosen speech route. Gemini uses `Engine.pushAudio`; Apple uses the bounded speech input queue and hosted caption engine. No Swift, Rust, allocation, locks, or logging run in the audio callback.

The capture ring has 64 slots of up to 4,096 frames, about 1 MiB. Overflow evicts the oldest ready audio. If the worker has already claimed the slot, the callback cannot wait; it drops the incoming chunk after two attempts. The worker also discards blocks older than 250 ms. The log reports dropped frames on Stop. Every 250 ms the worker checks the default output device and tap format; a changed device or sample rate rebuilds capture and clears pending audio. A missing device, unsupported format, or five seconds without callbacks ends the session with an explanation. Stop cancels feeding and releases the tap before stopping the engine.

Event callbacks pass through bounded Swift streams and are consumed in order on the main actor. A blocked UI can drop old display updates once its 128-event buffer is full; it never blocks audio capture. **Settings → Connection** shows callback numbers, segment IDs and translation revisions, and keeps the latest 1,000 log events. It also shows **Caption lag** as p50 and p95 over the latest 40 samples (and at least 3 samples). A sample is the time from an audible onset (the first captured sample with absolute amplitude at least `0.01`, or -40 dBFS, after 700 ms of quiet) to the first text of the next new caption. The log marks each sample. This is an audible-onset proxy, not speech detection; music or other audio before speech makes the numbers unsuitable as a speech-latency measurement.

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

The normal `./scripts/test-macos.sh` makes no provider calls. C tests cover the capture ring. Swift tests cover caption pairing, clipping, capture lifecycle (including pause, resume, and stop from paused, with a fake engine), the session limit, the monthly usage total (with a throwaway preferences suite), format validation, caption lag, event order, preferences and their migration, the sample captions, History retention rules, the export file names, Keychain, and window layout. Import tests cover mutual exclusion, History-off refusal, local URLs, playback pacing, pause waiting, cancellation, usage, error messages, file positions through fake Apple speech into real offline History, and conservative session-ID lookup. The three live commands call the real service and cost money. Pause other playback first: all system audio reaches Gemini during a capture check.

## Design

`Engine::push_audio` → resample to 16 kHz → Gemini Live WebSocket → caption events. The engine keeps one bounded queue on each side of the resampler; a full queue drops the oldest audio and counts it. Live Translate does its own voice detection and ends an utterance after 700 ms of silence. In Transcribe Live the core marks speech itself: it sends `activityStart` before the first audio at -40 dBFS or louder (with up to 300 ms of the quieter audio before it) and `activityEnd` after 700 ms below that level. An activity also ends at the next quiet chunk after 20 s, and after 30 s in any case; the next chunk starts a new one, so no audio falls between them. With the silence gate on, the core also stops sending audio after about 2 s of very quiet audio (RMS below 0.002), and sends again when sound returns. Pause stops sending at once and drops audio that arrives meanwhile; the core reports no error if the connection drops while paused or gated, and reconnects when audio flows again. Its answers arrive as small pieces of text; the core merges them into the caption so far, drops source-language sentences that leak into the translated stream, and sends a `Tentative` translation for every change. When the service ends the utterance, the core sends the source text and a `Final` translation and appends the caption to History. Continuous speech never reaches that silence, so a caption longer than 2.5 s is split at the first finished sentence. The engine reconnects with backoff after a failure. It reconnects without an error when the service announces its session time limit (the session is resumed with a handle) or when the session stops answering audible audio. After such a stall, the new session first gets up to 6 s of audio the old one never answered, so words near the cut are kept. On Stop with a caption open, the core sends 0.8 s of silence and the end of the audio, then waits until the caption text has not changed for 1 s (at most 3 s). Live, without the silence, Live Translate dropped the last word. A line that ends without a translation shows the original speech and a notice; the next translated line clears the notice. Transcription without translation uses Transcribe Live, which does not list 14 languages (for example Akan and Basque). The source list hides them while translation is off, and the core rejects them. A wrong key or model ends captions with one error. The provider sits behind a small trait (`SpeechProvider`), so another voice model can be added without changes to the engine.

`Service::Sarvam` replaces the Gemini provider with `SarvamRealtime` (`sarvam.rs`): Saaras on the realtime WebSocket with Sarvam's own voice detection, `mode=translate` for English targets, and the `/translate` text API for other targets. Translations run at the same time, but their finals are emitted in speech order. Context learning (`context.rs`) runs beside the dispatcher when the host passes a Gemini key. The dispatcher fixes learned names in every caption before `Captions` assigns segment IDs and writes History, reports each final to the learner, and passes each new answer to the provider through `SpeechProvider::set_prompt`.

`HostedEngine` accepts finished source and translated text from Swift. It assigns segment IDs, emits the same overlay events, and writes normal History rows without a network provider. Apple speech and the shared `AppleCaptionPipeline` feed it. Both core engines accept sound cues without closing the open speech caption. History rows within a session and exports are in start-time order, including cues that finish before earlier speech. A cue shows for 1 s in SRT and WebVTT. The file reader decodes on demand to mono Float32 at 16 kHz. Apple file input waits for capacity and keeps file positions; Gemini file input is paced and waits during pause. Both routes share capture controls and bounded delivery.

The bridge uses the [UniFFI proc-macro API](https://mozilla.github.io/uniffi-rs/latest/proc_macro/index.html). `doot-core` stays free of UniFFI and OS code. The FFI layer validates the settings, audio input, and History arguments, and never logs the key. The build sets `CARGO_PROFILE_RELEASE_STRIP=none`: with this host's Xcode 27 linker, stripped release proc-macro libraries failed to load.

## Known limits and unverified items

- **Apple captions, file import, and sound cues have fake and unit-test coverage only.** Real Apple speech recognition and translation were NOT run. English speech assets are not installed on the development Mac; one integration test skips until they are installed. No language assets were downloaded for these checks.
- **Sound cue accuracy is unmeasured.** Mixed speech, music, and laughter may produce wrong or missing cues. Live cue input is bounded and can drop old audio when analysis is slow.
- **A network drop during a Gemini import leaves a gap.** The core reconnects and the import continues, but the file keeps playing at playback speed, so the words in the gap are missing from the transcript. Only an error the core cannot recover from (a rejected key or model, or a History write failure) ends the import.
- **Cancel during "Finishing the last captions…" reports a cancelled import.** History is complete, but Doot does not offer the subtitle file. Export it from the session in History.
- **No paid Gemini call was made for the import path.** A real `testdata/en.wav` file was decoded and paced into a fake engine consumer. This checks reader-to-consumer plumbing and usage accounting, not service accuracy or subtitle alignment.
- **Live checks so far use synthetic speech from WAV files only** (`./scripts/test.sh --live` and `./scripts/test-macos.sh --live` passed on 2026-11-12). Real system capture in the app, music, several speakers, and long sessions have not been run with the new core. The Gemini protocol code is a port of the sibling `doot` gateway (`services/gateway/src/speech/gemini/live.ts`). The default model names (`gemini-3.5-live-translate-preview`, `gemini-3.5-transcribe-live`) come from that gateway; `GEMINI_MODEL` overrides them for the CLI and live tests, and the app's **Advanced** fields override them in the app.
- **Silence gate, live check of 2026-11-13:** one synthetic Spanish clip with a 4 s gap was captioned on one connection with the gate on, in both Live Translate (es → en) and Transcribe Live (es). Not checked: real system audio, music, long sessions, and quiet speech near the gate level.
- **Transcribe Live speech marks are checked on one synthetic clip only.** With Gemini's own detection, Transcribe Live ended speech while words were still spoken, once in the middle of continuous speech, and never transcribed the audio between its cuts ("bienvenidos al programa" became "bienvenidos al"). Live on 2026-11-13, with the core's marks, two runs of `testdata/gap.wav` kept every word in two sentences. The marks use a level rule, not speech detection: music or crowd noise keeps an activity open until the 20 s and 30 s limits, and quiet speech below -40 dBFS is outside an activity unless it follows louder audio within 700 ms. These values are not tuned on real audio. Live Translate still uses Gemini's detection, with `prefixPaddingMs` raised from 20 to 300, and kept every word of the same clip.
- **Pause and the session limit were not run against the real service.** They have unit tests with a fake engine only.
- **The new screens and controls were not checked by a person:** Apple route and language downloads, sound cues, file import progress and cancel, link import (the link field, download progress, and dropping a link from a browser), the subtitle save panel, the Usage section, the Advanced model fields, the sample preview, the pause button and paused status in the overlay, the History retention picker and its alert, and the VTT menu item. They compile and their logic is unit-tested. A person must check layout, light and dark appearance, and VoiceOver.
- **The estimated cost is only minutes sent times the number you type.** Doot has no price list.
- With the silence gate off, silence is sent to the service, and the service bills it. With it on (the default), the core stops sending after about 2 s of audio below an RMS level of 0.002. It is a level rule, not speech detection, and its values are untuned guesses; the live check above is the only test of it.
- Unanswered audio is replayed only after a stall, as in `doot`. After a lost connection it is not sent again, so words near that cut can be lost.
- Before the first answer on a connection, and in transcription-only mode, loudness stands in for speech. Fifteen seconds of music with no caption triggers a reconnect.
- With Live Translate, the source line and the translated line can end at different points, because Gemini sends the two streams separately. A source sentence can appear one caption early or late. `doot` behaves the same way.
- Finished text is removed from Gemini's repeated transcript by comparing letters and digits only. If Gemini changes a word in text that is already finished, that text is shown twice.
- Chinese, Japanese, Thai, and similar text is merged per character, without a word segmenter. Pieces of such captions are joined with spaces, as in `doot`.
- Sentence splitting uses simple rules for Latin, CJK, and Devanagari punctuation, not a full Unicode segmenter.
- The source-leak filter has word lists for English, Spanish, French, German, and Hindi only. For other pairs it does nothing.
- Gemini History times come from the time audio was sent, moved back by an estimated 1.5 s caption lag. Gemini SRT and VTT timings are approximate, including imports. Apple imports use file positions.
- **OpenAI is in the CLI and the live tests only, for comparison.** `--provider openai` uses `gpt-realtime-translate` with a target language (`OPENAI_API_KEY`) and `gpt-live-transcribe` without; `--model` replaces either. It was built from OpenAI's docs of 2026-11-13. Translation is one continuous text stream with no turns, so the core ends a line at each finished translated sentence, after 1.2 s without new text, or after 5 s while a line has no translation yet. Transcription uses the same speech marks as Transcribe Live, with one commit per activity. Audio goes from 16 to 24 kHz by linear interpolation. Not built: reconnect after a stall, session resumption, the context hint, and a Pause that ends the translation stream. Live on `gap.wav` (2026-11-13), translation was correct in 3 of 4 runs; in the first run the model skipped the first sentence. Transcription kept every word but heard "a todos" as "Lobos". The translated stream trailed the source by 1 to 4 s. Translated audio is received and ignored; whether it is billed is not documented.
- **Sarvam, live checks of 2026-11-14:** one synthetic Hindi clip (`testdata/hi.wav`) passed transcription, Hindi → English (Saaras translate mode), and Hindi → Tamil (text translation). The whole 9 s clip became one caption, because synthetic speech has no long pauses. Not checked: real system audio, Odia and other less common languages, long sessions, pause and resume against the real service, and Indian-to-Indian pairs on `mayura:v1` (the docs list only English ↔ Indian pairs; Doot falls back to `sarvam-translate:v1` when Mayura refuses a pair). Sarvam caption times use the sent-audio clock moved back by an estimated 1.5 s.
- **Name learning, live check of 2026-11-14:** one call fixed "Kilian Embappe" to "Kylian Mbappé" with `gemini-3.5-flash`. doot uses `gemini-3.8-flash`, but on 2026-11-14 it hung or returned HTTP 503 in every try, so Doot uses `gemini-3.5-flash` with a 5 s deadline (doot's 1.5 s cut most answers). Learning was not run in the app on real audio. A name inside unbroken Chinese or Japanese text is not replaced.
- **Link import was not run against a real server.** The checks, the 512 MB limit, and the redirect refusal have tests without a network. A person must check a real download, a drag of a link from Safari and Chrome, and the layout in light and dark mode and with VoiceOver. A file left by a forced quit stays in the system temporary folder.
- Not ported from `doot`: other cloud providers, speaker colours, and synced playback.
- Permission grant and revocation, physical headphones, sleep and wake, macOS 14.2, and long-run memory behaviour still need separate live checks with the new core.
