# Speaker model experiment (2026-11-14)

Which model should tell Doot who is speaking, so that each caption line can get a speaker colour? This folder compares three candidates on real audio with human labels. Nothing here is part of the app.

## Candidates

| System | What it is | Speakers | Size | Runs on |
|---|---|---|---|---|
| `nemotron3-low` | NVIDIA Nemotron 3 Diarization, CoreML port from FluidAudio, about 1 s delay | 8 | 193 MB | Swift (CoreML) |
| `sortformer2-low` | NVIDIA Streaming Sortformer v2.1, CoreML port from FluidAudio, about 1 s delay | 4 | 251 MB | Swift (CoreML) |
| `campp-3slot` | The sibling `doot-legacy` app's method: CAM++ voice fingerprints and its online clusterer, as shipped | 3 | 27 MB | Node (ONNX) |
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

## Round 2: smaller models (2026-11-14)

The first choice, `nemotron3-low`, is a 199 MB download. Round 2 tested smaller models in the same way: live, with 100 ms audio pieces, on the same clips.

| System | Download | Label delay (min to max) | AMI lines right | AMI confusion |
|---|---|---|---|---|
| `nemotron3-low` (16-bit, round 1) | 199 MB | 0.34 to 1.13 s | 84.9% | 2.6% |
| `nemotron3-s32-w8a8` (8-bit, `fast32-split-w8a8` preset) | 102 MB | 0.34 to 2.97 s | 86.3% | 2.3% |
| `pyannote-stream` (pyannote segmentation + 8-bit WeSpeaker, 3 s chunks every 1 s) | 13.7 MB | 0 to 0.99 s | 69.3% | 5.8% |
| `pyannote-3s-step3` (3 s chunks, no overlap) | 13.7 MB | 0 to 2.99 s | 69.5% | 7.5% |
| `pyannote-default` (10 s chunks) | 13.7 MB | 0 to 9.99 s | 58.4% | 15.2% |

- **The 8-bit Nemotron is as accurate as the 16-bit one on these meetings, at half the size.** Its labels come up to 3 s after the audio, because it reads 2.56 s per step. FluidInference publishes 8-bit builds only for this 2.88 s preset and a 10.56 s preset.
- **FluidInference's own benchmark warns about the 8-bit build.** On 16 AMI meetings, it counted the speakers correctly in 75.0% of meetings, against 93.8% for the 16-bit build with the same delay (`vendor/cards/nemotron3-README.md`). On our 9 clips, it found the same speaker counts as `nemotron3-low`.
- **pyannote is 15 times smaller but clearly less accurate.** It counts too many speakers on AMI (6 or 7 for 4). FluidAudio calls this diarizer "Legacy" and says it "performs poorly for low-latency streaming". The app would need an `autoreleasepool` around every chunk, or memory grows by about 2.6 MB per chunk.
- **Training data:** pyannote segmentation-3.0 was trained on AMI and VoxConverse training sets with no splits named, so its VoxConverse scores are probably too good. WeSpeaker was trained on VoxCeleb only.
- **Licences:** Nemotron OpenMDW-1.1; pyannote segmentation MIT; WeSpeaker CC-BY-4.0.
- **Peak memory**, measured the same way for the whole 9-clip run: `nemotron3-low` 377 MB, `nemotron3-s32-w8a8` 407 MB, pyannote about 385 MB.

Runner commands: `$R nemotron3:fast32-split-w8a8 vendor/models/nemotron3-s32 out/nemotron3-s32-w8a8 clips/*.wav` and `$R pyannote:3,1 vendor/models/pyannote out/pyannote-stream clips/*.wav` (`pyannote:<window>,<step>` in seconds). The models come from `FluidInference/nemotron-3-diarization-coreml@25a90f9` and `FluidInference/speaker-diarization-coreml@7eab74f`.

## Phase 3 speaker model comparison (2026-12-20)

Keep the current 102 MB model for now. The low-latency model can report a speaker about 1.8 s sooner in the worst case of the cached streaming run. It needs a 199 MB download and got seven more short replies right, but missed five more longer turns. Neither model reliably separates overlapping voices.

| Cached measurement | Current `fast32-split-w8a8` | `nemotron3-low` |
|---|---:|---:|
| Model size | 102.1 MB | 199.1 MB |
| Speaker label delay with 100 ms chunks | 0.34–2.97 s | 0.34–1.13 s |
| Correct speaker for turns of at least 1 s | 315/365 (86.3%) | 310/365 (84.9%) |
| Correct speaker for shorter turns | 162/332 (48.8%) | 169/332 (50.9%) |
| Short turns with one voice | 56/85 (65.9%) | 59/85 (69.4%) |
| Short turns with other voices present | 106/247 (42.9%) | 110/247 (44.5%) |
| Fraction of simultaneous speech detected | 46.7% | 46.4% |
| Fraction of overlap reports that were correct | 87.8% | 87.0% |

We rescored cached outputs for three four-person AMI meetings (ES2004a, IS1009a and TS3003a, 56.6 minutes total). The inputs are `clips/ami-*.rttm` and their matches in `out/nemotron3-s32-w8a8` and `out/nemotron3-low`. We excluded VoxConverse because it appears in the training data.

For each meeting, use the speaker mapping and 10 ms frames in `score.py`. Count the voice with the most active frames during each reference turn. Pool counts across meetings, including turns with no prediction. A turn counts as overlapping if at least one frame has two or more reference voices. For overlap detection, compare those frames with frames where the model reports at least two voices. The two models detected 11,734 and 11,654 of 25,118 overlap frames respectively.

These results describe the models before Doot splits captions. The cached runner drops spans under 200 ms. Doot reads 10 ms frames and generally keeps spans of at least 120 ms. The delay measures when speaker labels become available. It excludes live audio capture, transcription, translation and drawing. Compare both models on the same live replay before switching defaults.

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

# 3. CAM++. Needs the sibling `doot-legacy` checkout with its dependencies and speaker model.
(cd ../../../doot-legacy/services/gateway && ./node_modules/.bin/tsx "$OLDPWD/campp-replay.ts")

# 4. Score.
uv run --python 3.14 score.py clips out
uv run --python 3.14 score.py --self-test
```

`clips/`, `out/`, and `vendor/` are git-ignored. `campp-replay.ts` imports the `doot-legacy` gateway through a relative path to the sibling checkout.
