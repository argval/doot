> Development log for Doot — formerly the project README, moved here on 19 Dec 2026. Kept verbatim as a record of design decisions, checks, and known limits.

# Doot


Live captions and translation for whatever plays on your Mac. The Swift app captures system audio and shows captions in a floating overlay. Choose Gemini Live or the experimental Apple on-device route. The Rust core gives captions segment IDs, sends overlay events, and saves History. The core has no OS code.

**Status (2026-11-13):** The core was rewritten on 2026-11-12. The earlier pipeline (voice detection → Deepgram → stabilizer → LLM translation) is gone. Gemini now uses one streaming voice model. This branch adds Apple on-device speech and translation, sound cues, and local file import with subtitle export. It also adds a silence gate, pause and resume, usage and session limits, model fields, History retention, a sample caption preview, and caption lag percentiles. Offline Rust and Swift tests cover the new logic. Real Gemini WAV checks from 2026-11-12 and a silence-gate check from 2026-11-13 are described below. Apple recognition and translation, import with real speech services, and sound cue accuracy remain unverified. See [Known limits and unverified items](#known-limits-and-unverified-items). On 2026-11-14 this branch added a Sarvam route for English and Indian languages, name learning with a Gemini text model, and import from an HTTPS link. See [Sarvam captions](#sarvam-captions-indian-languages) and [Name learning](#name-learning). The `feature/speaker-colours` branch (2026-11-14) adds optional speaker colours with a downloadable speaker model that runs on this Mac. See [Speaker colours](#speaker-colours). The `feature/wlk-ideas` branch (2026-11-15) adds ideas taken from WhisperLiveKit: an audio source choice (all system audio, one app, or the microphone), stable text in live captions, a note when captions run late, a names glossary, correction of saved names, and the CLI commands `bench` and `timing`. See [Audio source](#audio-source), [Stable text and the late note](#stable-text-and-the-late-note), and [Name learning](#name-learning). None of these was checked with a real speech service, a real app tap, or a real microphone. `PLAN.md` describes the earlier pipeline and is kept for history only.

## Setup

1. Clone `https://github.com/argval/doot.git`, open the `doot` folder, and install Rust (stable).
2. `cp .env.example .env` and fill in `GEMINI_API_KEY` (and `SARVAM_API_KEY` for the Sarvam CLI and live tests). `.env` is git-ignored. Only the CLI and the development tests read it. The app does not use provider keys: cloud captions in the app need a Doot account (see [Doot account](#doot-account)).
3. `./scripts/make-testdata.sh` regenerates the test clips in `testdata/` (macOS `say`; the speech is synthetic, so latency and accuracy numbers are optimistic).

## Local app development

To test cloud captions on this Mac without setting up Google sign-in or payments:

```sh
./scripts/dev.sh                 # build Rust and Swift, start the server, and open Doot
./scripts/dev.sh --skip-core     # after Swift-only edits
./scripts/dev.sh --skip-build    # reopen the existing Debug app
./scripts/dev.sh --server-only   # run only the local account server
```

Use the repo-root `.env` from Setup above. Set at least one of `GEMINI_API_KEY`,
`SARVAM_API_KEY`, or `OPENAI_API_KEY`, then choose that service under
**Settings → Setup → Advanced → Speech**. The command lists the services with a key
and fails clearly if none are set. Provider keys stay in the server process.

The command starts the real relay at `http://127.0.0.1:8787` and signs the Debug app
in as `dev@example.test`. This local account gets a free Beta plan with 300 test
minutes, reset each time the command starts. Google and Polar are disabled.
The server checks the account before it launches the app; this makes no provider call.
Starting captions, importing audio, or learning names calls real providers and can cost money.
Choose **All System Audio**, play some speech on the Mac, and start captions.
Allow macOS audio capture if it asks. This setup does not bypass audio permissions.

Keep the terminal open. Quit Doot or press **Ctrl+C** to stop this dev session.
The private, ignored `.dev/` folder holds the dev database, a temporary session
token, and `app.log`. Server messages appear in the terminal. The command never
prints the token. Shutdown revokes and removes it. Signing out in the app also
revokes it; restart the command to sign in again.

The Debug app reads the token only when the launcher supplies `DOOT_DEV_TOKEN_FILE`
and its server URL is local. Release builds ignore that setting. The normal account
database and login Keychain are untouched. The app still uses its existing preferences
and caption History. Quit any other Doot instance before running this command.
If port 8787 is occupied, the command fails instead of using the other process.

The default command needs the Mac build tools listed below, plus Bun 1.4 or later.
No new dependency is needed. `--skip-core` requires a previous full build;
`--skip-build` requires a current Debug app. The offline checks remain:

```sh
./scripts/test-server.sh         # server type check and tests, including dev account setup
./scripts/test-macos.sh          # build and Swift tests; no paid calls without --live
./scripts/test.sh                # Rust lint and unit tests
```

This is a local environment for real cloud captions. The offline unit tests use
fake services; the app itself still needs a real speech service for cloud captions.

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

For an experimental Gemini text route, add `--text-translate --dst en` to `transcribe` or `bench`. It sends audio to Transcribe Live, then translates draft and finished text with `gemini-3.5-flash`. Requests include known names and up to two finished lines as context. Each request has a 3 s timeout; a failed final translation keeps the original speech and shows a warning. This route is off by default and has no app Settings switch. It makes additional text requests. The earlier comparison hit this key's text quota, so a speed or accuracy advantage has not been established. Relay use still has the existing text request limit.

### Compare services: `bench`

```sh
./core/target/debug/doot-cli bench --dir clips/ --src en                     # every service that has a key
./core/target/debug/doot-cli bench --dir clips/ --providers gemini,sarvam --src hi --out table.md
./core/target/debug/doot-cli timing --result exported.srt --reference correct.vtt   # offline, free
./core/target/debug/doot-cli transcribe --wav talk.wav --src en --glossary "Kylian Mbappé,Vinícius Júnior"
```

`bench` runs every `<name>.wav` in the folder through each service, one run after another, in real time. `<name>.txt` beside a clip is its reference text and gives the word error rate. `<name>.srt` or `<name>.vtt` beside a clip is its reference subtitle file and gives the timing offset. Both are optional. Before it starts, `bench` prints the plan: clips, minutes of audio, services, and minutes sent. **Every run of `bench` or `transcribe` calls the real services and costs money, because the CLI loads the repo-root `.env` by itself.** A failed run shows as "failed" and the bench continues. The table has one row per clip and service, then one summary row per service with the pooled word error rate (all errors per all reference words) and the median lags. `--out` also writes the table as Markdown.

`timing` scores the times of a subtitle file against a reference subtitle file (SRT or WebVTT). It spreads the words of each cue evenly over the cue, matches equal words, and prints the matched words, the median and 90th percentile absolute offset, and the mean signed offset (positive = the captions come late). Word times inside a cue are estimates, so the precision is limited by the cue length. In `bench`, History times are shifted by the connection time first, because History counts from the start of the engine and the clip starts after the service connects.

The erasure line and the bench table also show **stable erased** words: words that were shown as stable (see [Stable text and the late note](#stable-text-and-the-late-note)) and were then replaced, for example by the final line.

### Relay mode

In relay mode the core does not call Gemini, Sarvam, or OpenAI directly. It calls the Doot relay, which holds the provider keys and counts the minutes of each plan. The core config field `relay` (FFI: `relay_url`) is the relay base URL. When it is set, `api_key` and `context_key` hold the Doot session token. The token goes in an `Authorization: Bearer` header, never in a URL. When the relay refuses the account (no sign-in, no plan, minutes used up, or another session started), captions stop with a `CaptionEvent::Account` event and do not reconnect. The Mac app uses relay mode for every cloud route, with the token of the signed-in Doot account. The Apple on-device route does not use it.

```sh
DOOT_TOKEN=... ./core/target/debug/doot-cli transcribe --wav testdata/es.wav --src es --dst en --relay https://relay.example.com
```

`--relay` works with `transcribe` and `bench`. The URL must use `https` (or `http` for `localhost` and `127.0.0.1` only). With `--relay`, every service uses the token in `DOOT_TOKEN` instead of its provider key. The relay forwards each call to the real service, so these runs also cost money.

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

This builds `doot-ffi`, generates the Swift bindings, packages `DootFFI.xcframework`, generates the Xcode project from `macos/project.yml`, and builds the app. Xcode also downloads the FluidAudio package on the first build. The local Swift package in `macos/DootCore` connects the generated bindings to the XCFramework. Binaries, bindings, and the Xcode project are generated and git-ignored. After the first build, `./scripts/build-macos.sh --skip-core` rebuilds only the Swift app. Rebuild the core after changing Rust code.

Open **Settings… → Setup** from Doot's menu bar icon. For cloud captions, sign in under **Account** (see [Doot account](#doot-account)). The normal app does not load `.env`. Choose the source language (or **Auto detect**) and, for translation, turn **Translate captions** on and choose the target language. **What's playing?** takes an optional show, film, or match name (up to 80 characters); Gemini gets it as a spelling hint at the start of each capture. The Doot server allows its fixed models only, so the app has no model fields. **Preview Sample Captions** (Setup) plays a short scripted run in the overlay. It uses no account, no audio, and no engine, and it saves nothing. It follows the translation setting and cannot be paused. On the Gemini route, translation uses Live Translate. Transcription uses Transcribe Live. **Check Setup** checks local fields only. It does not call the server. During capture, Gemini receives the system audio through the Doot server, and the audio counts toward the minutes of your plan.

### Doot account

Cloud captions (Gemini, Sarvam, and OpenAI) need a Doot account with a plan. The Doot server holds the provider keys, counts the minutes, and enforces the plan. The app keeps only a Doot session token, in the login Keychain (service `dev.doot.phase2.providers`, account `doot`). Provider keys that an older build saved in the same service stay untouched, and the app does not read them. Apple on-device captions need no account and no network.

- **Server:** the app reads the server URL from the Info.plist key `DootServerURL`. The build setting `DOOT_SERVER_URL` in `macos/project.yml` fills it; the default is `http://localhost:8787` because the production server does not exist yet. The core accepts `https`, or `http` only for `localhost` and `127.0.0.1`. The Info.plist allows local `http` with `NSAllowsLocalNetworking` only.
- **Sign in:** **Setup → Account → Sign in with Google** opens a sign-in window (`ASWebAuthenticationSession`). The server does the Google part and returns a one-time code to `doot://auth`. The app trades the code for the token with a PKCE verifier (RFC 7636, S256), so the app never sees a Google credential. A closed window returns to the signed-out state with no message.
- **Account:** the section shows the email, the plan, "X of Y minutes used", and the date the minutes reset (or the date a canceled plan ends). A failed payment shows a line with **Manage Plan**. At 80% or more of the minutes, the section shows a warning, and the overlay shows one note at the start of a cloud session. The account loads at launch, when Settings opens, when a cloud session starts and ends, every 60 s while it runs, and when the app becomes active.
- **Plans:** without a plan, or when the minutes are used up, the section lists the plans that the server offers. **Choose** and **Manage Plan** ask the server for a payment page and open it in the browser. Only an `https` link opens. When you come back to the app, the account loads again.
- **Sign out** tells the server, then deletes the token on this Mac, also when the server cannot be reached. Any answer of HTTP 401 also deletes the token.
- **When the server stops captions,** the overlay shows the reason with its Settings button: "Sign in to Doot to use cloud captions." (the token is deleted), "This account has no plan.", "The minutes of this period are used up.", or "Captions started on another device with this account." A cloud start while signed out shows the first message and does not start.

### Apple on-device captions

In **Setup → Advanced → Speech**, choose **Apple · On-device · Experimental**. This route needs macOS 26 or later and an explicit source language. It has no Auto detect. Choose installed speech and translation languages, or use **Download Apple Languages** in Setup to download them. Only that button requests downloads. Capture and import never download assets and never fall back to Gemini. A missing or unsupported language shows an error with a Settings recovery.

Apple speech recognition and translation run on this Mac. No audio or caption text leaves the Mac. No account is needed and no minutes are used. Session usage stays at 0. The silence gate and session limit apply only to cloud captions.

Use the menu bar, the overlay's capture button, or **⌘⇧D** to start and stop. **Pause Captions** (menu bar item and a button next to the overlay's capture button) appears while a capture runs. Pause finishes and saves the open caption, then Doot sends no audio until you choose **Resume Captions**. The overlay says "Paused · no audio is sent". The capture of system audio keeps running, but the core drops that audio. Settings stay locked, History keeps one session, and Stop works from the paused state. While paused, Doot shows no "only silence is arriving" warning and takes no caption lag samples. Hover over the overlay to reveal its language controls and resize grip. The overlay floats across Spaces and requests visibility over full-screen apps without activating Doot. Drag it to move it. **Enable Click-through** passes mouse events to the app underneath; use the menu bar to unlock it. Hiding the overlay or closing Settings does not stop capture. Doot has no Dock icon.

Captions update in place by segment ID. When translation is on, the target language stays in the main slot and the source stays in a smaller subtitle. A caption that is still open is drawn lighter; the finished caption uses the normal style. Repeated or lower revisions and updates after a final translation are ignored. The overlay retains at most three segments. Settled rows fade after ten seconds; pending rows are kept for up to thirty seconds. **Settings → Captions** controls text size, transparency, and the source line. **Caption applause, laughter, and music** adds `[applause]`, `[laughter]`, and `[music]` on both speech routes, including imports. It runs on this Mac and is off by default. It is experimental and can be wrong on mixed audio. The setting applies to the next session. **General** includes click-through and resetting the window position and size.

### Sarvam captions (Indian languages)

In **Setup → Advanced → Speech**, choose **Sarvam · Indian languages**. It uses the Doot account like Gemini. Sarvam recognizes English and 22 Indian languages, and **Auto detect**. The language lists show only those languages, and translation targets are English or an Indian language. For another target, such as Hindi → French, use Gemini.

- **Transcription:** Sarvam's Saaras model (`saaras:v4`) sends live text, then a final line when the speaker pauses for about 0.5 s.
- **Into English:** Saaras translates the speech itself. The live line shows the original speech; the finished line shows the English translation.
- **Into another Indian language** each finished line goes to Sarvam's text translation (`mayura:v1` for English and the 10 main Indian languages, else `sarvam-translate:v1`). Doot displays new speech while earlier translations finish. A failed translation or a timeout after 4 s leaves the original speech and a notice.

Sarvam receives the system audio and, for other targets, the recognized text, through the Doot server. The audio counts toward the minutes of your plan. The silence gate, pause, session limit, usage meter, History, and import work as on the Gemini route. Sarvam always uses its default model.

### Speaker colours

Speaker colours are optional, and the app does not include the speaker model. In **Settings → Captions → Speakers**, choose **Download Speaker Model** (about 102 MB). Doot downloads it once from Hugging Face, at a fixed version, and checks the SHA-256 checksum of every file. Then it loads the model once, because Core ML needs about 10 s to prepare a model the first time it is used on a Mac. A model that does not load is deleted, and the section shows why. The section shows the progress and a **Cancel Download** button. A failed or cancelled download leaves nothing behind and offers **Try Again**. Capture never starts a download. The model is stored beside History in `~/Library/Application Support/dev.doot.phase2/SpeakerModel`. **Remove Speaker Model…** deletes it after a confirmation. It is locked while a capture, preview, or import runs.

When the model is ready, **Colour captions by speaker** appears and is on by default. A finished caption line first shows the grey bar. Its speaker's colour fades in when the model knows the speaker, usually within 1 to 3 s: the first voice heard in the session is citron, the second is warm white, and the third is olive. A fourth or later voice, and a line with no known speaker, keep the grey bar. The live line stays citron. VoiceOver reads "Speaker 2:" before the line. History saves the speaker number of each line (1 to 8), and the JSON export includes it. When the model is ready, **Preview Sample Captions** shows the three colours without a key.

The speaker model runs on this Mac: NVIDIA Nemotron 3 Diarization, an 8-bit CoreML build (`fast32-split-w8a8`), through the [FluidAudio](https://github.com/FluidInference/FluidAudio) Swift package (Apache-2.0; the model card states the OpenMDW-1.1 licence). No audio leaves the Mac for it, and nothing is billed. It needs about 400 MB of memory while a session runs. It reads 2.56 s of audio per step, so it knows who spoke up to about 3 s after the audio. The setting applies to the next session.

- It works on the Gemini and Sarvam routes, for live capture and for imports. The Apple on-device route has no speaker colours.
- `experiments/speakers/` has the comparison that chose this model, with the numbers and their limits.

### Audio source

**Setup → Audio → Audio source** chooses what Doot listens to: **All system audio** (default), one app, or **Microphone**. It applies to the next capture and is locked while a capture runs. File and link imports ignore it.

- **One app:** Doot taps only that app's audio processes, so other apps are not captioned and not billed. Helper processes are grouped under the app in this order: the app's own process or bundle ID, a program inside the app's bundle, a bundle ID that starts with the app's ID, then the process that macOS holds responsible. The last rule uses a private macOS call and is there for Safari, whose audio comes from a WebKit process outside Safari. Without that call, Safari audio is not found. The list shows only apps that have played sound since they started, and it is read when the Setup page appears. If the app has no audio process at Start, or all of them go away during a session, capture ends with "Play something in <App>, then start again." Doot does not wait for the app. A helper that starts or exits restarts the tap, which drops pending audio; three restarts in 60 s end the session. It needs the same Screen & System Audio Recording access as all system audio.
- **Microphone:** for speech in the same room. Doot reads the default input device and mixes it to mono. Memory is limited to about 1 MiB; the oldest audio is dropped first and counted. A change of input device restarts capture. macOS asks for Microphone access at the first start; after a denial, Doot shows a button that opens Privacy & Security → Microphone. The microphone audio goes to the chosen speech service, and Gemini or Sarvam bill it. With the Apple route it stays on this Mac. Speaker colours, sound cues, pause, usage, the session limit, and History work as with system audio.

### Stable text and the late note

The original transcript has a **stable** part in the normal colour and a lighter tail that can still change. A word becomes stable when two updates in a row agree on it. Text without spaces, such as Chinese, Japanese, and Thai, agrees per character. Only the final transcript can revise stable words. Translation drafts can change in full because later words can change the meaning of earlier words.

Apple, Sarvam text translation and the experimental Gemini text route release the live caption as soon as the source finishes. Each translation result resolves the oldest pending source on that connection. The segment ID and revision identify the line to update. A failed translation clears its draft and keeps the original speech. A late result cannot bring an expired line back to the overlay. History retains the line even after it leaves the overlay.

When two captions compete for space, the overlay keeps the ending of the previous line if at least one row fits. If only one row fits, it shows the current line.

### Reading the timing diagnostics

Open **Settings → Connection** during or after live capture. **Caption lag** measures the time from a new sound to the first caption text. **Timing diagnostics** separates the first phrase (Cold), speech after at least 700 ms of quiet or a manual pause (Post-pause), and continuous speech (Ongoing). Music and background sounds can start a measurement before speech begins. A continuous phrase has no new sound onset, so only the intervals between events are available.

- **Capture → worker** includes the time to collect a 50 ms chunk. **Capture → network send** ends when the local WebSocket write completes. It includes queued audio, replay and any time held for speech detection. The server can still be processing the audio. Apple runs locally and has no network measurement.
- Compare **Onset → first source** with **Onset → first translation** to see how long each takes. Translation can arrive first. The intervals from first source to stable words or translation use only matching events in that order. A failed translation contributes no final translation time.
- **Source final → speaker** includes any wait for a translation and the speaker model. **First text → overlay frame** measures the time until the first display callback after the overlay draws the caption. This estimates presentation time. A hidden overlay supplies no frame samples.

p50 is the median and p95 shows slower cases. Each stage keeps its latest 40 samples in memory. Network sends use the last 256 frames. A count such as `40/65` means 40 of 65 samples are in the window. A single cold start is one observation. These measurements contain no audio or words. The separate event log and optional History contain caption text.

### Name learning

**Setup → Spelling help → Learn names from captions** is on by default. In the app it uses the Doot account, through the Doot server. It is off on the Apple route. After two finished lines (or one line of at least 24 characters), and then on the next finished line after 6 more lines or 8 s, the core sends the last 12 captions (and the original speech lines when translating) and your **What's playing?** hint to `gemini-3.5-flash`. The model names the show and corrects proper names, for example "Kilian Embappe" → "Kylian Mbappé". The core then:

- replaces the misheard names in later captions before they are shown and saved, and
- sends the show name and the names to the speech service. Sarvam uses them from the next utterance. Gemini Live uses them on its next new connection, not on a resumed one.

A call that fails, times out (5 s), or is rate limited is skipped, and captions continue. On the Sarvam and OpenAI routes, name learning also sends caption text to Gemini. Doot keeps at most 48 names per session.

**Names and terms** (Setup → Spelling help) is a list that you type: one term per line, or separated by commas. Doot keeps at most 50 terms of 2 to 48 characters and drops repeats. It sends them to the speech service from the first connection, with or without name learning (Gemini and Sarvam; not the Apple route). When learning is on, the terms also go to the text model, and your spelling always wins over the model's spelling. The CLI flag is `--glossary "A,B"`.

**Sarvam word list.** On the Sarvam route with `saaras:v4` (the default), Doot also sends a word list as Sarvam's `keyterms`, which biases recognition more directly than the prompt sentence. It holds at most 50 terms of at most 64 characters: your glossary first, then names already heard, then likely names. Sarvam reads it only when a connection opens, so the first connection gets your glossary only, and a reconnect (after a network drop or a session renewal) gets the learned names too. The prompt sentence still changes during the session. Doot never reconnects only to send a new list. On 2026-11-15 one live run on `testdata/hi.wav` with an 80-character hint and 50 keyterms connected and transcribed without errors; whether the list improves names was not measured.

**Saved lines are corrected.** When the learned names change, Doot also corrects the lines of this session that are already in History, and the finished lines that still wait for their speaker. It writes a temporary file and renames it over the session file, and only when a line changes. If that fails, the old file stays and Doot shows one status message. Lines already shown in the overlay do not change.

**One last check at the end.** At Stop, or at the end of an import, Doot makes one more name call if finished lines came after the last call. Then it corrects the saved lines. The call gets at most 2.5 s inside the time that Stop already waits. If the open caption needs most of that time, or the call fails, the check is skipped.

**Names likely to be said.** When learning is on and a title is known (your **What's playing?** hint at Start, or else the first title Gemini guesses from the captions), Doot makes one extra call to list the people, teams, places, and terms of that program, for example both squads, or the main cast. Up to 30 names go into the speech service's spelling prompt as "Names likely to be said", and into the next name-learning prompt, so a name can be right the first time it is said. Each new title gets one lookup, and a session makes at most 3. The speech prompt holds at most 60 names: your whole glossary first, then names already heard, then likely names. The hint is optional; type one only when the guess is wrong. While capture runs, the menu bar menu shows what Doot knows, for example "Listening to: Arsenal vs Chelsea · 28 names". Without search, the list comes from what Gemini already knows, so it can miss recent changes such as a new signing or a new season.

**Google Search for name lists** is a core option (`name_search`) that the app does not use: the Doot server refuses it, so the app always passes it off. When it is on, the name-list call uses Google Search, and Google bills each search. Only that call searches; the name-learning calls never do, so they keep their 5 s limit. A lookup gets 12 s. If Google refuses the search (HTTP 429 or another 4xx, for example no search quota on the free tier), Doot shows "Google Search was refused (quota or plan), so name lists come from Gemini alone." once, looks the same title up again without search, and does not try search again in that session. On 2026-11-15 the project key got HTTP 429 `RESOURCE_EXHAUSTED` for every search call, so search with a billed key is still unchecked.

### Usage

**Settings → Connection → Usage** shows how much audio Doot sent in this session. It updates about once a second while a capture runs. The minutes of your plan are counted by the Doot server and shown under **Setup → Account**.

- **Pause after** (Off, 15, 30, 60, or 120 minutes) pauses a capture or Gemini import when that much audio has been sent in the session. This uses the same path as the pause button. The overlay says "Session limit reached (30 min). Resume to continue." **Resume** allows another full interval. The limit applies to the next capture or import. The check runs about once a second, so a capture can send up to a second more than the limit.
- **Stop sending audio during silence** is on by default. Sent audio counts toward your minutes. After about 2 s of very quiet audio (below an RMS level of 0.002, about -54 dBFS) the core stops sending audio, and it sends again when sound returns. The core code calls its threshold values untuned guesses. Captions resume with the sound. It applies to the next capture.

### History

**Settings → History** lists saved sessions, newest first. Search matches the session name, the language codes, and the caption text. Open a session to read it, rename it, copy its text, export it as TXT, SRT, WebVTT (VTT), or JSON, or delete it. **Save new caption sessions** is on by default; turn it off before a capture if you do not want a transcript. The setting applies to the next capture. **Keep sessions** chooses how long sessions stay: Keep until deleted (default), 7, 30, or 90 days. Doot deletes older sessions when it starts and when you change the setting, off the main thread, and then reloads the list. Choosing a shorter period asks first ("Sessions older than 7 days will be deleted. This cannot be undone."); Cancel keeps the old choice. A failed delete shows an error on the History page.

Sessions are stored on this Mac in `~/Library/Application Support/dev.doot.phase2/History`, one JSON Lines file per session. Raw audio is never saved. A session file appears with its first finished caption, and each finished caption is appended at once, so a crash can lose open captions and lines still waiting for translation or a speaker. Gemini Stop waits up to 3 s for the last words of the open caption, then finishes and saves it. Apple drains speech and translation with bounded waits; a timeout can lose the last words. Deletion is automatic only when you choose a retention period.

### Import a local file or link

Open **Settings → History → Choose audio or video…**, or drop one local audio or video file onto the caption overlay. Click-through must be off for the overlay to receive drops. Files must have a readable, unprotected audio track.

To import from a link, paste a direct HTTPS link to one audio or video file in **History** and press **Make subtitles**. You can also drag one link from a browser onto the overlay. Doot downloads the file first. History and the overlay show "Downloading <name>…" with the bytes received, and **Cancel import** stops the download. Then the file goes through the same import as a local file, and Doot deletes the downloaded copy when the import ends. Doot refuses a link before it uses the network when it is not `https`, has a user name or password, or points at `localhost`, a `.local` name, or a numeric address. A download stops at 512 MB. Doot refuses every redirect, so use the final file link, or download the file yourself and drop it here. A link that opens a webpage is refused.

**Save new caption sessions** must be on. If it is off, Doot explains how to turn it on in History. Import uses the current languages and speech route. Capture, sample preview, and import each run alone. Languages and the route stay locked until import ends.

- **Apple:** runs on this Mac, needs installed language assets, and has no service charge. It can run faster than playback. Caption times use file positions.
- **Gemini:** asks for confirmation before starting. The alert shows the file duration and explains that the audio counts toward the minutes of your plan. Import sends at playback speed, so it takes about as long as the file, plus setup and final captions. Usage counts the audio sent. Caption times use the core's sent-audio clock and are approximate, especially after a pause.

The overlay and History page show the file name and progress. **Pause Captions**, **Resume Captions**, and Gemini's **Pause after** limit make the reader wait; it does not read ahead or discard paused file audio. **Cancel import** releases the file and keeps captions made so far in History as a normal session. It does not delete them.

At the end, Doot flushes the last words, saves the session, and offers **Save subtitles**. SubRip (SRT) is the default; the format control also offers WebVTT (VTT). Cancelling Save keeps History. If there is no transcript, Doot says so and opens no save panel. If the new session cannot be identified safely, export it from History instead.

### Capture

Select Start, allow Doot to record system audio when macOS asks, then play speech in another app. With the default audio source (all system audio), capture uses a private Core Audio process tap, excludes Doot's own process, and does not record the microphone. [Audio source](#audio-source) describes the one-app tap and Microphone mode; the rest of this section also applies to the one-app tap. The tap down-mixes to mono without muting playback. A C IOProc copies Float32 samples and hardware timestamps into a preallocated ring using lock-free atomics. A worker drains it and sends 50 ms chunks at the tap's actual sample rate to the chosen speech route. Cloud routes use `Engine.pushCapturedAudio`; Apple uses the bounded speech input queue and hosted caption engine. No Swift, Rust, allocation, locks, or logging run in the audio callback.

The capture ring has 64 slots of up to 4,096 frames, about 1 MiB. Overflow evicts the oldest ready audio. If the worker has already claimed the slot, the callback cannot wait; it drops the incoming chunk after two attempts. The worker also discards blocks older than 250 ms. The log reports dropped frames on Stop. Every 250 ms the worker checks the default output device and tap format; a changed device or sample rate rebuilds capture and clears pending audio. A missing device, unsupported format, or five seconds without callbacks ends the session with an explanation. Stop cancels feeding and releases the tap before stopping the engine.

Event callbacks pass through bounded Swift streams and are consumed in order on the main actor. A blocked UI can drop old display updates once its 128-event buffer is full; it never blocks audio capture. **Settings → Connection** shows callback numbers, segment IDs and translation revisions, and keeps the latest 1,000 log events. It also shows **Caption lag** as p50 and p95 over the latest 40 samples (and at least 3 samples). A sample is the time from an audible onset (the first captured sample with absolute amplitude at least `0.01`, or -40 dBFS, after 700 ms of quiet) to the first text of the next new caption. The log marks each sample. This is an audible-onset proxy, not speech detection; music or other audio before speech makes the numbers unsuitable as a speech-latency measurement.

macOS requires `NSAudioCaptureUsageDescription`, which is included in the app's explicit `Info.plist`. If no audible audio arrives within eight seconds, the window suggests checking permission and playback. Silence alone cannot prove that permission was denied: Apple provides no public audio-tap permission preflight API. Use **Open audio permissions** to open Privacy & Security, then find **Screen & System Audio Recording** and enable Doot. Restart Doot after changing access.

The build scripts disable bundle code signing for local checks and do not set a development team. Distribution assumes personal, development-signed use. Notarization is untested.

## Test the Swift app

```sh
./scripts/test-macos.sh                 # build + C buffer tests + Swift tests, no provider calls
./scripts/test-macos.sh --live          # also a real WAV through Gemini Live, using repo-root .env
SMOKE_DST_LANG=de ./scripts/test-macos.sh --live      # the same, with English → German translation
./scripts/test-live-capture.sh          # real system capture → Gemini; needs a Gemini key in the Keychain account `gemini` from an older build
./scripts/test-soak.sh                  # 30 minutes of real capture and translation; needs .env
```

The normal `./scripts/test-macos.sh` makes no provider calls. C tests cover the capture ring. Swift tests cover caption pairing, clipping, capture lifecycle (including pause, resume, and stop from paused, with a fake engine), the session limit, the Doot account (sign-in, PKCE, the account answer, sign-out, HTTP 401, billing links, and account events, all with a fake server), format validation, caption lag, event order, preferences and their migration, the sample captions, History retention rules, the export file names, Keychain, and window layout. Import tests cover mutual exclusion, History-off refusal, local URLs, playback pacing, pause waiting, cancellation, usage, error messages, file positions through fake Apple speech into real offline History, and conservative session-ID lookup. The three live commands call the real service and cost money. Pause other playback first: all system audio reaches Gemini during a capture check.

## Design

`Engine::push_audio` → resample to 16 kHz → Gemini Live WebSocket → caption events. The engine keeps one bounded queue on each side of the resampler; a full queue drops the oldest audio and counts it. Live Translate does its own voice detection and ends an utterance after 700 ms of silence. In Transcribe Live the core marks speech itself: it sends `activityStart` before the first audio at -40 dBFS or louder (with up to 300 ms of the quieter audio before it) and `activityEnd` after 700 ms below that level. An activity also ends at the next quiet chunk after 20 s, and after 30 s in any case; the next chunk starts a new one, so no audio falls between them. With the silence gate on, the core also stops sending audio after about 2 s of very quiet audio (RMS below 0.002), and sends again when sound returns. Pause stops sending at once and drops audio that arrives meanwhile; the core reports no error if the connection drops while paused or gated, and reconnects when audio flows again. Its answers arrive as small pieces of text; the core merges them into the caption so far, drops source-language sentences that leak into the translated stream, and sends a `Tentative` translation for every change. When the service ends the utterance, the core sends the source text and a `Final` translation and appends the caption to History. Continuous speech never reaches that silence, so a caption longer than 2.5 s is split at the first finished sentence. The engine reconnects with backoff after a failure. It reconnects without an error when the service announces its session time limit (the session is resumed with a handle) or when the session stops answering audible audio. After such a stall, the new session first gets up to 6 s of audio the old one never answered, so words near the cut are kept. On Stop with a caption open, the core sends 0.8 s of silence and the end of the audio, then waits until the caption text has not changed for 1 s (at most 3 s). Live, without the silence, Live Translate dropped the last word. A line that ends without a translation shows the original speech and a notice; the next translated line clears the notice. Transcription without translation uses Transcribe Live, which does not list 14 languages (for example Akan and Basque). The source list hides them while translation is off, and the core rejects them. A wrong key or model ends captions with one error. The provider sits behind a small trait (`SpeechProvider`), so another voice model can be added without changes to the engine.

Gemini and OpenAI transcription use the first and last audible frames of an activity to time a caption when available. The 20 s and 30 s limits end provider requests. An unfinished sentence can continue across those limits. A pause of 700 ms, a manual pause or Stop closes the fragment. The recognizer can still group several sentences or speakers into a single result. The speaker model assigns one label per caption.

Transcribe Live waits for the service to confirm an activity end before it starts the next one. Speech that arrives meanwhile is held and sent in order; after 2 s without confirmation, the core tries the next activity anyway. Pause and Stop drain held speech within the existing 3 s flush limit. OpenAI transcription does not use this confirmation wait. Cumulative Transcribe Live snapshots can correct words in earlier finished captions, so duplicate removal aligns small word changes before it extracts the new text. Incremental translation pieces use exact matching to avoid removing similar but new speech.

`Service::Sarvam` replaces the Gemini provider with `SarvamRealtime` (`sarvam.rs`): Saaras on the realtime WebSocket with Sarvam's own voice detection, `mode=translate` for English targets, and the `/translate` text API for other targets. Translations run at the same time, but their finals are emitted in speech order. Context learning (`context.rs`) runs beside the dispatcher when the host passes a Gemini key. The dispatcher fixes learned names in every caption before `Captions` assigns segment IDs and writes History, reports each final to the learner, and passes each new answer to the provider through `SpeechProvider::set_prompt`.

Speakers: `SpeakerDetector` (Swift) gets the same audio chunks as the engine, converts them to 16 kHz, and runs the model on one worker. After each 2.56 s step it calls `Engine.addSpeaker` for each turn (a speaker number, and how long ago the turn started and ended), then `Engine.speakersCovered` with how far the model has reported. The core (`captions.rs`) keeps one minute of turns. A finished line sends its text events at once, then waits. When the model has covered the line's whole audio span, or 4 s after the line's audio ended (`SPEAKER_WAIT_MS`), the core gives the line the speaker who talked longest in it, sends a `Speaker` event, and saves the line to History. Stop decides every waiting line with the turns known then. The app sets `EngineSettings.speakerLabels` only when it runs the model, so without it lines are saved at once. A crash can lose up to 4 s more of History than without speaker colours. The model lives for the whole session, so a pause or a change of output device keeps the speaker numbers. A model failure shows one status line, and captions continue. The model code is the only Mac-only part.

`HostedEngine` accepts finished source and translated text from Swift. It assigns segment IDs, emits the same overlay events, and writes normal History rows without a network provider. Apple speech and the shared `AppleCaptionPipeline` feed it. Both core engines accept sound cues without closing the open speech caption. History rows within a session and exports are in start-time order, including cues that finish before earlier speech. A cue shows for 1 s in SRT and WebVTT. The file reader decodes on demand to mono Float32 at 16 kHz. Apple file input waits for capacity and keeps file positions; Gemini file input is paced and waits during pause. Both routes share capture controls and bounded delivery.

The bridge uses the [UniFFI proc-macro API](https://mozilla.github.io/uniffi-rs/latest/proc_macro/index.html). `doot-core` stays free of UniFFI and OS code. The FFI layer validates the settings, audio input, and History arguments, and never logs the key. The build sets `CARGO_PROFILE_RELEASE_STRIP=none`: with this host's Xcode 27 linker, stripped release proc-macro libraries failed to load.

## Known limits and unverified items

- **Apple captions, file import, and sound cues have fake and unit-test coverage only.** Real Apple speech recognition and translation were NOT run. English speech assets are not installed on the development Mac; one integration test skips until they are installed. No language assets were downloaded for these checks.
- **Sound cue accuracy is unmeasured.** Mixed speech, music, and laughter may produce wrong or missing cues. Live cue input is bounded and can drop old audio when analysis is slow.
- **A network drop during a Gemini import leaves a gap.** The core reconnects and the import continues, but the file keeps playing at playback speed, so the words in the gap are missing from the transcript. Only an error the core cannot recover from (a rejected key or model, or a History write failure) ends the import.
- **Cancel during "Finishing the last captions…" reports a cancelled import.** History is complete, but Doot does not offer the subtitle file. Export it from the session in History.
- **No paid Gemini call was made for the import path.** A real `testdata/en.wav` file was decoded and paced into a fake engine consumer. This checks reader-to-consumer plumbing and usage accounting, not service accuracy or subtitle alignment.
- **Live checks so far use synthetic speech from WAV files only** (`./scripts/test.sh --live` and `./scripts/test-macos.sh --live` passed on 2026-11-12). Real system capture in the app, music, several speakers, and long sessions have not been run with the new core. The Gemini protocol code is a port of the sibling `doot-legacy` gateway (`services/gateway/src/speech/gemini/live.ts`). The default model names (`gemini-3.5-live-translate-preview`, `gemini-3.5-transcribe-live`) come from that gateway; `GEMINI_MODEL` overrides them for the CLI and live tests, and the app's **Advanced** fields override them in the app.
- **Silence gate, live check of 2026-11-13:** one synthetic Spanish clip with a 4 s gap was captioned on one connection with the gate on, in both Live Translate (es → en) and Transcribe Live (es). Not checked: real system audio, music, long sessions, and quiet speech near the gate level.
- **Transcribe Live speech marks are checked on one synthetic clip only.** With Gemini's own detection, Transcribe Live ended speech while words were still spoken, once in the middle of continuous speech, and never transcribed the audio between its cuts ("bienvenidos al programa" became "bienvenidos al"). Live on 2026-11-13, with the core's marks, two runs of `testdata/gap.wav` kept every word in two sentences. The marks use a level rule, not speech detection: music or crowd noise keeps an activity open until the 20 s and 30 s limits, and quiet speech below -40 dBFS is outside an activity unless it follows louder audio within 700 ms. These values are not tuned on real audio. Live Translate still uses Gemini's detection, with `prefixPaddingMs` raised from 20 to 300, and kept every word of the same clip.
- **Pause and the session limit were not run against the real service.** They have unit tests with a fake engine only.
- **The new screens and controls were not checked by a person:** Apple route and language downloads, sound cues, file import progress and cancel, link import (the link field, download progress, and dropping a link from a browser), the subtitle save panel, the Usage section, the Account section, the sample preview, the pause button and paused status in the overlay, the History retention picker and its alert, and the VTT menu item. They compile and their logic is unit-tested. A person must check layout, light and dark appearance, and VoiceOver.
- **The Doot account was not checked against a real server.** The server is written at the same time (phase 2 and 3), and billing comes in phase 4. Unit tests use a fake server that follows the contract. Not run: a real Google sign-in window, a real payment page, the return from the browser, and the account events from a real server. Nobody has looked at the Account section in light mode, dark mode, or with VoiceOver.
- With the silence gate off, silence is sent to the service, and the service bills it. With it on (the default), the core stops sending after about 2 s of audio below an RMS level of 0.002. It is a level rule, not speech detection, and its values are untuned guesses; the live check above is the only test of it.
- Unanswered audio is replayed only after a stall, as in `doot-legacy`. After a lost connection it is not sent again, so words near that cut can be lost.
- Gemini Live Translate and OpenAI translation speak their translation, so very fast speech can leave them far behind the audio. When a translated sentence comes 10 s or more after its source sentence, Doot starts a new session without the backlog and shows "Gemini translation fell N s behind; skipped ahead to catch up" (or "OpenAI translation …"). The words in that backlog are not translated. The lag is counted by sentence ends, so a sentence the translation drops makes it read one sentence too high until the turn ends (Gemini) or the text pauses (OpenAI). The 10 s limit is not tuned with the real services. Sarvam and Apple translate text line by line, and their queues are already bounded.
- Before the first answer on a connection, and in transcription-only mode, loudness stands in for speech. Fifteen seconds of music with no caption triggers a reconnect.
- With Live Translate, the source line and the translated line can end at different points, because Gemini sends the two streams separately. A source sentence can appear one caption early or late. `doot-legacy` behaves the same way.
- Finished text is removed from Gemini's repeated transcript by comparing letters and digits only. If Gemini changes a word in text that is already finished, that text is shown twice.
- Chinese, Japanese, Thai, and similar text is merged per character, without a word segmenter. Pieces of such captions are joined with spaces, as in `doot-legacy`.
- Sentence splitting uses simple rules for Latin, CJK, and Devanagari punctuation, not a full Unicode segmenter.
- The source-leak filter has word lists for English, Spanish, French, German, and Hindi only. For other pairs it does nothing.
- Gemini Live Translate, OpenAI translation and sentence splits without word timestamps still use an estimated 1.5 s offset from the audio clock. Subtitle timings are approximate. Apple uses speech ranges when available and preserves file positions on import.
- **OpenAI is a speech route in the app (Setup → Advanced → Speech → OpenAI Realtime), in the CLI, and in the live tests.** The app uses the Doot account for it, offers Gemini's language list (OpenAI publishes none, so a refused language fails when it connects), and always uses the default OpenAI models. The hint and glossary do not reach OpenAI; they help only through name learning. Pause and the silence gate stop the audio but keep the translation socket open; the open line ends on the idle timer. **The app route was not run against the real service or checked by a person** (2026-11-16): only offline Rust, FFI, and Swift unit tests cover it. `--provider openai` uses `gpt-realtime-translate` with a target language (`OPENAI_API_KEY`) and `gpt-live-transcribe` without; `--model` replaces either. It was built from OpenAI's docs of 2026-11-13. Translation is one continuous text stream with no turns, so the core ends a line at each finished translated sentence, after 1.2 s without new text, or after 5 s while a line has no translation yet. Transcription uses the same speech marks as Transcribe Live, with one commit per activity. Audio goes from 16 to 24 kHz by linear interpolation. Not built: reconnect after a stall, session resumption, the context hint, and a Pause that ends the translation stream. Live on `gap.wav` (2026-11-13), translation was correct in 3 of 4 runs; in the first run the model skipped the first sentence. Transcription kept every word but heard "a todos" as "Lobos". The translated stream trailed the source by 1 to 4 s. Translated audio is received and ignored; whether it is billed is not documented.
- **Sarvam, live checks of 2026-11-14:** one synthetic Hindi clip (`testdata/hi.wav`) passed transcription, Hindi → English (Saaras translate mode), and Hindi → Tamil (text translation). The whole 9 s clip became one caption, because synthetic speech has no long pauses. Not checked: real system audio, Odia and other less common languages, long sessions, pause and resume against the real service, and Indian-to-Indian pairs on `mayura:v1` (the docs list only English ↔ Indian pairs; Doot falls back to `sarvam-translate:v1` when Mayura refuses a pair). Sarvam caption times use the sent-audio clock moved back by an estimated 1.5 s.
- **Name learning, live check of 2026-11-14:** one call fixed "Kilian Embappe" to "Kylian Mbappé" with `gemini-3.5-flash`. doot-legacy uses `gemini-3.8-flash`, but on 2026-11-14 it hung or returned HTTP 503 in every try, so Doot uses `gemini-3.5-flash` with a 5 s deadline (doot-legacy's 1.5 s cut most answers). Learning was not run in the app on real audio. A name inside unbroken Chinese or Japanese text is not replaced.
- **Link import was not run against a real server.** The checks, the 512 MB limit, and the redirect refusal have tests without a network. A person must check a real download, a drag of a link from Safari and Chrome, and the layout in light and dark mode and with VoiceOver. A file left by a forced quit stays in the system temporary folder.
- **Speaker colours were not checked on real system audio.** The 8-bit model scored 86.3% of caption-length turns right on three held-out meetings (`experiments/speakers/`, round 2). The app's download from Hugging Face and its detector were run by a test: the detector labelled all 11 caption-length turns of one 100 s two-speaker clip fed in real time. FluidInference's benchmark says this 8-bit build counts speakers less reliably than the 16-bit one (75% against 94% of 16 meetings); our 9 clips did not show it. Not checked: a real capture in the app, film, sport, music, and sessions longer than 25 minutes. Known limits:
  - One line has one colour. A line that two people speak gets the colour of the one who talked longer.
  - A line whose speaker is not known 4 s after its audio ends keeps the grey bar.
  - Gemini line times are estimates (see below), so a line next to a speaker change can get the wrong colour. Sarvam line times are late by the network delay.
  - Speaker numbers start again in each session, and a speaker is not recognized across sessions.
  - The bars in the overlay and the Speakers section were not checked by a person in light mode, dark mode, or with VoiceOver. The download was run against Hugging Face by a test, not from the Settings button. The colour fade was not seen.
- Not ported from `doot-legacy`: other cloud providers, mid-line speaker splits, and synced playback.
- Permission grant and revocation, physical headphones, sleep and wake, macOS 14.2, and long-run memory behaviour still need separate live checks with the new core.
- **The `feature/wlk-ideas` additions have unit-test coverage only.** Not run: a real tap of one app (Chrome, Safari, an Electron app), a real microphone capture and its permission prompt, the stable text and the late note on real provider output, the glossary and the saved-line corrections with the real text model, Google Search, and `bench` with reference files. During development, `bench` was run by mistake on `testdata/en.wav` (four runs of about 9 s on Gemini, OpenAI, and Sarvam). Those runs completed, but they had no reference text and no reference subtitles. Nobody has looked at the new Settings controls or the overlay changes in light mode, dark mode, or with VoiceOver.
- **Microphone blocks may arrive late.** Doot asks for blocks of about 100 ms. macOS may deliver longer blocks. The capture loop drops audio older than 250 ms, so blocks near 400 ms would lose audio.
- **A correct name that contains the misheard word can double.** For example, the pair "messi → Lionel Messi" turns "Lionel Messi" into "Lionel Lionel Messi". This was already true for new captions, and it now also applies to saved lines.
- **A signed build with the hardened runtime needs the audio-input entitlement** for Microphone mode. The local unsigned build needs none.
