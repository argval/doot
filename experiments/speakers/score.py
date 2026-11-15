# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "scipy"]
# ///
"""Scores speaker labels against ground truth.

    uv run score.py clips out            # clips/<clip>.rttm vs out/<system>/<clip>.rttm
    uv run score.py --self-test

DER (diarization error rate) is the standard number: missed speech + false
speech + wrong speaker, per second of true speech, with no forgiveness collar.
"Lines right" is the Doot number: of the true speaker turns of at least 1 s
(about one caption line), how many get the right speaker by majority vote.
"""

from __future__ import annotations

import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from scipy.optimize import linear_sum_assignment

FRAME_S = 0.01
LINE_MIN_S = 1.0

Turn = tuple[float, float, str]  # start s, end s, speaker


@dataclass
class Score:
    der: float
    miss: float
    false_alarm: float
    confusion: float
    lines: int
    lines_right: float
    lines_wrong: float
    lines_unlabeled: float
    ref_speakers: int
    hyp_speakers: int


def read_rttm(path: Path) -> list[Turn]:
    """Reads `SPEAKER file 1 start duration <NA> <NA> speaker ...` lines."""
    turns: list[Turn] = []
    for line in path.read_text().splitlines():
        parts = line.split()
        if len(parts) >= 8 and parts[0] == "SPEAKER":
            start, duration = float(parts[3]), float(parts[4])
            turns.append((start, start + duration, parts[7]))
    return turns


def activity(turns: list[Turn], frames: int) -> tuple[np.ndarray, list[str]]:
    """Boolean matrix [frame, speaker]: who talks in each 10 ms frame."""
    speakers = sorted({speaker for _, _, speaker in turns})
    matrix = np.zeros((frames, len(speakers)), dtype=bool)
    for start, end, speaker in turns:
        matrix[round(start / FRAME_S) : round(end / FRAME_S), speakers.index(speaker)] = True
    return matrix, speakers


def score(ref_turns: list[Turn], hyp_turns: list[Turn]) -> Score:
    """Maps hypothesis speakers to true speakers one-to-one (most shared time), then counts errors."""
    end = max(end for _, end, _ in ref_turns + hyp_turns)
    frames = round(end / FRAME_S) + 1
    ref, ref_names = activity(ref_turns, frames)
    hyp, _ = activity(hyp_turns, frames)

    overlap = ref.T.astype(np.int64) @ hyp.astype(np.int64)  # [ref speaker, hyp speaker] shared frames
    rows, cols = linear_sum_assignment(-overlap)
    hyp_for_ref = dict(zip(rows.tolist(), cols.tolist()))

    n_ref, n_hyp = ref.sum(axis=1), hyp.sum(axis=1)
    total = int(n_ref.sum())
    miss = int(np.maximum(n_ref - n_hyp, 0).sum())
    false_alarm = int(np.maximum(n_hyp - n_ref, 0).sum())
    correct = sum(int((ref[:, r] & hyp[:, h]).sum()) for r, h in hyp_for_ref.items())
    confusion = int(np.minimum(n_ref, n_hyp).sum()) - correct

    right = wrong = unlabeled = 0
    for start, stop, speaker in ref_turns:
        if stop - start < LINE_MIN_S:
            continue
        votes = hyp[round(start / FRAME_S) : round(stop / FRAME_S)].sum(axis=0)
        if votes.size == 0 or votes.max() == 0:
            unlabeled += 1
        elif hyp_for_ref.get(ref_names.index(speaker)) == int(votes.argmax()):
            right += 1
        else:
            wrong += 1
    lines = max(right + wrong + unlabeled, 1)

    return Score(
        der=(miss + false_alarm + confusion) / total,
        miss=miss / total,
        false_alarm=false_alarm / total,
        confusion=confusion / total,
        lines=right + wrong + unlabeled,
        lines_right=right / lines,
        lines_wrong=wrong / lines,
        lines_unlabeled=unlabeled / lines,
        ref_speakers=ref.shape[1],
        hyp_speakers=hyp.shape[1],
    )


def report(clips: Path, out: Path) -> None:
    """Prints one Markdown table per system, and the mean over its clips."""
    for system in sorted(p for p in out.iterdir() if p.is_dir()):
        print(f"\n### {system.name}\n")
        print("| clip | speakers (true → found) | DER | miss | false | confusion | lines | right | wrong | no label |")
        print("|---|---|---|---|---|---|---|---|---|---|")
        scores: list[Score] = []
        for hyp_path in sorted(system.glob("*.rttm")):
            ref_path = clips / hyp_path.name
            if not ref_path.exists():
                print(f"| {hyp_path.stem} | no ground truth | | | | | | | | |")
                continue
            s = score(read_rttm(ref_path), read_rttm(hyp_path))
            scores.append(s)
            print(
                f"| {hyp_path.stem} | {s.ref_speakers} → {s.hyp_speakers} | {s.der:.1%} | {s.miss:.1%} | {s.false_alarm:.1%} "
                f"| {s.confusion:.1%} | {s.lines} | {s.lines_right:.1%} | {s.lines_wrong:.1%} | {s.lines_unlabeled:.1%} |"
            )
        if scores:
            mean = lambda field: float(np.mean([getattr(s, field) for s in scores]))  # noqa: E731
            print(
                f"| **mean of {len(scores)}** | | {mean('der'):.1%} | {mean('miss'):.1%} | {mean('false_alarm'):.1%} "
                f"| {mean('confusion'):.1%} | {sum(s.lines for s in scores)} | {mean('lines_right'):.1%} "
                f"| {mean('lines_wrong'):.1%} | {mean('lines_unlabeled'):.1%} |"
            )


def self_test() -> None:
    """Two speakers, 10 s each. The hypothesis swaps names (free) and gets 2 s of B wrong."""
    ref = [(0.0, 10.0, "A"), (10.0, 20.0, "B")]
    perfect = score(ref, [(0.0, 10.0, "x"), (10.0, 20.0, "y")])
    assert perfect.der == 0 and perfect.lines_right == 1, perfect
    partial = score(ref, [(0.0, 12.0, "x"), (12.0, 20.0, "y")])
    assert abs(partial.der - 0.1) < 1e-9 and abs(partial.confusion - 0.1) < 1e-9, partial
    assert partial.lines_right == 1, partial
    silent = score(ref, [(0.0, 10.0, "x")])
    assert abs(silent.miss - 0.5) < 1e-9 and silent.lines_unlabeled == 0.5, silent
    print("self-test passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    elif len(sys.argv) == 3:
        report(Path(sys.argv[1]), Path(sys.argv[2]))
    else:
        sys.exit(__doc__)
