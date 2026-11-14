# Speaker model experiment (2026-11-14)

Which model should tell Doot who is speaking, so that each caption line can get a speaker colour? This folder compares three candidates on real audio with human labels. Nothing here is part of the app.

## Candidates

| System | What it is | Speakers | Size | Runs on |
|---|---|---|---|---|
| `nemotron3-low` | NVIDIA Nemotron 3 Diarization, CoreML port from FluidAudio, about 1 s delay | 8 | 193 MB | Swift (CoreML) |
| `sortformer2-low` | NVIDIA Streaming Sortformer v2.1, CoreML port from FluidAudio, about 1 s delay | 4 | 251 MB | Swift (CoreML) |
| `campp-3slot` | The sibling `doot` app's method: CAM++ voice fingerprints and its online clusterer, as shipped | 3 | 27 MB | Node (ONNX) |
| `campp-8slot` | The same, with 8 speaker slots | 8 | 27 MB | Node (ONNX) |

All four run as a live stream: a label uses only the audio up to that time plus the stated delay. A label that was given is never changed later.

## Results

"Lines right" is the number that matters for Doot: of the true speaker turns of 1 s or more (about one caption line), the share that get the right speaker. "Confusion" is the share of speech time given to the wrong speaker. Values are the mean over the clips.

| Test set | System | Lines right | Confusion |
|---|---|---|---|
| AMI test, 3 meetings, 4 speakers, 57 min | `nemotron3-low` | 84.9% | 2.6% |
| | `sortformer2-low` | 83.9% | 2.7% |
| | `campp-3slot` | 57.1% | 8.8% |
| | `campp-8slot` | 56.2% | 8.1% |
| VoxConverse dev, 6 clips, 2 to 10 speakers, 25 min | `nemotron3-low` | 93.7% | 1.0% |
| | `sortformer2-low` | 81.6% | 12.5% |
| | `campp-3slot` | 61.7% | 24.0% |
| | `campp-8slot` | 84.2% | 7.4% |

`out/score.md` has the table for each clip.

- **AMI is the fair test.** The Nemotron 3 model card lists the AMI test set for evaluation only. The Sortformer card lists AMI as training data and does not name the splits.
- **VoxConverse is not a fair test for the NVIDIA models.** Both model cards list VoxConverse as training data, so those scores are probably too good. They still show the speaker limits: Sortformer (4) and `campp-3slot` (3) fail on the 7- and 10-speaker clips.
- **Nemotron 3 and Sortformer are equal with 4 speakers or fewer.** Nemotron 3 is better with more speakers, is smaller, and is about twice as fast.
- **CAM++ is clearly behind,** although it got help the others did not get: its speech and silence marks came from the human labels.

## Measurements (M5 Pro, macOS 27)

| | `nemotron3-low` | `sortformer2-low` | CAM++ |
|---|---|---|---|
| Label delay after the audio | 0.34 to 1.13 s | 0.58 to 1.06 s | about 1.0 s after a pause, about 1.6 s for a change with no pause |
| Speed | about 66× real time | about 35× real time | about 14× real time |
| Peak memory | about 200 MB | about 230 MB | not measured |
| Default chip | GPU (Neural Engine also works, about 26× real time) | GPU | CPU |

- Nemotron 3 showed no drift in a 25-minute session: its miss rate stayed level in each 3-minute block.
- The licence on the Nemotron 3 cards is OpenMDW-1.1 ("permits commercial use"). The Sortformer v2.1 licence is stated three different ways (CC-BY-4.0, NVIDIA Open Model License). FluidAudio is Apache-2.0.

## Limits of this test

- The clips are meetings, debates, news, and panels. No film, sport, or music was tested, and no clip came from Doot's own system-audio capture.
- The "miss" and DER columns on AMI are not useful. The AMI labels count pauses inside a sentence as speech, so every system shows 15 to 35% miss there. Use "lines right" and "confusion".
- `ami-TS3003a` is very quiet (mean level -46.7 dB). The CAM++ clusterer skips windows below its silence level, so it left 39% of the lines without a label on that clip.
- The `-high` (long delay, best quality) settings were not run. They need more model downloads of 200 to 255 MB each.
- The CAM++ runs used ideal speech and silence marks. A real provider reports them later.

## Run it again

```sh
cd experiments/speakers

# 1. Clips. VoxConverse: download data/dev-00000-of-00005.parquet (485 MB) from
#    https://huggingface.co/datasets/diarizers-community/voxconverse
uv run --python 3.14 fetch_clips.py dev-00000.parquet clips
#    AMI: ES2004a, IS1009a, TS3003a `Mix-Headset.wav` from the AMI corpus mirror, converted to
#    16 kHz mono PCM16 as clips/ami-<id>-4spk.wav, with the `only_words` test RTTM files from
#    https://github.com/pyannote/AMI-diarization-setup as clips/ami-<id>-4spk.rttm.

# 2. NVIDIA models. Clone https://github.com/FluidInference/FluidAudio into vendor/FluidAudio
#    (tested at commit 16780f0) and put the CoreML models in vendor/models/nemotron3 and
#    vendor/models/sortformer.
swift build -c release --package-path fluidaudio-runner
R=fluidaudio-runner/.build/out/Products/Release/runner
$R nemotron3 vendor/models/nemotron3 out/nemotron3-low clips/*.wav
$R sortformer vendor/models/sortformer out/sortformer2-low clips/*.wav

# 3. CAM++. Needs the sibling `doot` checkout with its dependencies and speaker model.
(cd ../../../doot/services/gateway && ./node_modules/.bin/tsx "$OLDPWD/campp-replay.ts")

# 4. Score.
uv run --python 3.14 score.py clips out
uv run --python 3.14 score.py --self-test
```

`clips/`, `out/`, and `vendor/` are git-ignored. `campp-replay.ts` imports the `doot` gateway by its absolute path on this Mac.
