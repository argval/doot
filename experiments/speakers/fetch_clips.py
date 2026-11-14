# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pyarrow", "soundfile"]
# ///
"""Makes the test clips from one VoxConverse shard (real YouTube debates, news, and panels).

    uv run fetch_clips.py dev-00000.parquet clips

The shard comes from https://huggingface.co/datasets/diarizers-community/voxconverse
(data/dev-00000-of-00005.parquet, 485 MB). Each clip becomes `clips/<name>.wav`
(16 kHz mono PCM16) and `clips/<name>.rttm` (who spoke when, labelled by people).
`clips/READY` marks the end.
"""

from __future__ import annotations

import io
import sys
from pathlib import Path

import numpy as np
import pyarrow.parquet as pq
import soundfile as sf

SAMPLE_RATE = 16_000
MIN_S, MAX_S = 180.0, 600.0
PER_BUCKET = 2


def bucket(speakers: int) -> str | None:
    """Clips are grouped by how many people speak, so the test covers easy and hard cases."""
    if speakers < 2:
        return None
    return "2" if speakers == 2 else "3-4" if speakers <= 4 else "5+"


def pick(durations: list[float], speakers: list[int], min_s: float = MIN_S, max_s: float = MAX_S) -> list[int]:
    """Row numbers of the two shortest clips of each bucket within the duration limits."""
    chosen: list[int] = []
    for name in ("2", "3-4", "5+"):
        rows = [i for i, d in enumerate(durations) if min_s <= d <= max_s and bucket(speakers[i]) == name]
        chosen += sorted(rows, key=lambda i: durations[i])[:PER_BUCKET]
    return sorted(chosen)


def main(shard: Path, out: Path, min_s: float = MIN_S, max_s: float = MAX_S) -> None:
    table = pq.read_table(shard)
    starts = table["timestamps_start"].to_pylist()
    ends = table["timestamps_end"].to_pylist()
    names = table["speakers"].to_pylist()
    durations = [max(e, default=0.0) for e in ends]
    rows = pick(durations, [len(set(n)) for n in names], min_s, max_s)
    if not rows:
        sys.exit("No clip fits the duration and speaker limits.")
    out.mkdir(parents=True, exist_ok=True)
    for row in rows:
        audio = table["audio"][row].as_py()
        samples, rate = sf.read(io.BytesIO(audio["bytes"]), dtype="float32", always_2d=True)
        if rate != SAMPLE_RATE:
            sys.exit(f"Row {row} is {rate} Hz; the clips must be {SAMPLE_RATE} Hz.")
        clip = f"vox{row:02d}-{len(set(names[row]))}spk"
        sf.write(out / f"{clip}.wav", samples.mean(axis=1), SAMPLE_RATE, subtype="PCM_16")
        lines = [
            f"SPEAKER {clip} 1 {s:.3f} {e - s:.3f} <NA> <NA> {n} <NA> <NA>"
            for s, e, n in sorted(zip(starts[row], ends[row], names[row]))
        ]
        (out / f"{clip}.rttm").write_text("\n".join(lines) + "\n")
        print(f"{clip}: {durations[row]:.0f} s, {len(lines)} turns")
    (out / "READY").touch()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(Path(sys.argv[1]), Path(sys.argv[2]))
