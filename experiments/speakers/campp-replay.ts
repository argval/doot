// Replays clips through Doot's production CAM++ online clusterer and writes RTTM files.
//
//   tsx campp-replay.ts [clipsDir] [outDir]     (defaults: ./clips and ./out next to this file)
//
// Each <clipsDir>/<clip>.wav (16 kHz mono PCM16) plus <clip>.rttm (ground truth) is fed
// as 50 ms chunks with VAD edges derived from the ground truth (speech vs silence only,
// gaps under 500 ms bridged). Output: <outDir>/<system>/<clip>.rttm for two systems.
import { readFile, mkdir, readdir, writeFile } from "node:fs/promises";
import path from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";
import { SpeakerIdentity, DEFAULT_HOP_MS, type SpeakerAssignment } from "/Users/argvalue/Developer/doot-stuff/doot/services/gateway/src/session/speaker-identity.js";
import { OnnxSpeakerEmbedder } from "/Users/argvalue/Developer/doot-stuff/doot/services/gateway/src/speech/embedding/onnx-embedder.js";
import type { SpeakerEmbedder } from "/Users/argvalue/Developer/doot-stuff/doot/services/gateway/src/session/speaker-embedder.js";

const CHUNK_MS = 50;
const BRIDGE_MS = 500;
const SYSTEMS = [
  { name: "campp-3slot", maxSpeakers: undefined },
  { name: "campp-8slot", maxSpeakers: 8 },
];

interface Span { startMs: number; endMs: number }
interface Turn extends Span { speaker: string }
interface Reported extends SpeakerAssignment { reportedAtMs: number }
interface Delays { fresh: number[]; midTurn: number[]; midTurnNever: number }

const here = path.dirname(fileURLToPath(import.meta.url));
const clipsDir = path.resolve(process.argv[2] ?? path.join(here, "clips"));
const outDir = path.resolve(process.argv[3] ?? path.join(here, "out"));

const embedder = await OnnxSpeakerEmbedder.load();
const timing = { calls: 0, ms: 0 };
const timed: SpeakerEmbedder = {
  minWindowMs: embedder.minWindowMs,
  sameSpeakerThreshold: embedder.sameSpeakerThreshold,
  preferCurrentMargin: embedder.preferCurrentMargin,
  async embed(pcm, signal) {
    const started = performance.now();
    try { return await embedder.embed(pcm, signal); } finally { timing.calls += 1; timing.ms += performance.now() - started; }
  },
  close: () => embedder.close(),
};

const clips = (await readdir(clipsDir)).filter((file) => file.endsWith(".wav")).map((file) => path.basename(file, ".wav")).sort();
const totals = new Map(SYSTEMS.map((system) => [system.name, { fresh: [], midTurn: [], midTurnNever: 0 } as Delays]));
try {
  for (const clip of clips) {
    const pcm = readWavPcm16(await readFile(path.join(clipsDir, `${clip}.wav`)));
    const reference = readRttm(await readFile(path.join(clipsDir, `${clip}.rttm`), "utf8"));
    const vad = vadTurns(reference);
    const speechMs = vad.reduce((sum, turn) => sum + turn.endMs - turn.startMs, 0);
    for (const system of SYSTEMS) {
      timing.calls = 0;
      timing.ms = 0;
      const started = performance.now();
      const { assignments, errors } = await replay(timed, pcm, vad, system.maxSpeakers);
      const wallS = (performance.now() - started) / 1000;
      await mkdir(path.join(outDir, system.name), { recursive: true });
      await writeFile(path.join(outDir, system.name, `${clip}.rttm`), toRttm(clip, causalSpans(assignments)));
      const delays = onsetDelays(reference, vad, assignments);
      const total = totals.get(system.name)!;
      total.fresh.push(...delays.fresh);
      total.midTurn.push(...delays.midTurn);
      total.midTurnNever += delays.midTurnNever;
      console.log(
        `${clip} ${system.name}: embedded ${timing.calls} expected ${expectedWindows(vad)} (speech ${(speechMs / 1000).toFixed(1)} s / hop ${DEFAULT_HOP_MS} ms = ${(speechMs / DEFAULT_HOP_MS).toFixed(0)}), `
        + `wall ${wallS.toFixed(1)} s, mean embed ${(timing.ms / Math.max(timing.calls, 1)).toFixed(1)} ms, errors ${errors}`,
      );
    }
  }
  for (const [name, delays] of totals) {
    console.log(`${name} label delay (audio ms from onset to first report): fresh ${describe(delays.fresh)}; mid-turn ${describe(delays.midTurn)}, never flipped ${delays.midTurnNever}`);
  }
} finally {
  await embedder.close();
}

/**
 * Feeds 50 ms chunks in audio-time order and awaits idle() after each one, so an
 * embedding always finishes before the next chunk, as in production (36 ms vs 500 ms hop).
 * Speech starts fire before the chunk that contains them, ends after it.
 */
async function replay(embed: SpeakerEmbedder, pcm: Int16Array, vad: Span[], maxSpeakers?: number) {
  const assignments: Reported[] = [];
  let clockMs = 0;
  let errors = 0;
  const identity = new SpeakerIdentity({
    embedder: embed,
    maxSpeakers,
    onAssignment: (assignment) => assignments.push({ ...assignment, reportedAtMs: clockMs }),
    onError: () => { errors += 1; },
  });
  const samplesPerChunk = CHUNK_MS * 16;
  let nextStart = 0;
  let nextEnd = 0;
  for (let offset = 0; offset < pcm.length; offset += samplesPerChunk) {
    const atMs = offset / 16;
    const endMs = Math.min(offset + samplesPerChunk, pcm.length) / 16;
    clockMs = endMs;
    while (nextStart < vad.length && vad[nextStart]!.startMs < endMs) identity.noteSpeechStart(vad[nextStart++]!.startMs);
    const chunk = pcm.subarray(offset, offset + samplesPerChunk);
    identity.pushAudio(new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength), atMs);
    while (nextEnd < nextStart && vad[nextEnd]!.endMs <= endMs) identity.noteSpeechEnd(vad[nextEnd++]!.endMs);
    await identity.idle();
  }
  while (nextEnd < nextStart) identity.noteSpeechEnd(vad[nextEnd++]!.endMs);
  await identity.idle();
  identity.close();
  return { assignments, errors };
}

/** Union of all speakers' speech, gaps under 500 ms bridged; carries no speaker identity. */
function vadTurns(reference: Turn[]): Span[] {
  const sorted = reference.map(({ startMs, endMs }) => ({ startMs, endMs })).sort((a, b) => a.startMs - b.startMs);
  const merged: Span[] = [];
  for (const span of sorted) {
    const last = merged.at(-1);
    if (last && span.startMs - last.endMs < BRIDGE_MS) last.endMs = Math.max(last.endMs, span.endMs);
    else merged.push({ ...span });
  }
  return merged;
}

/** Windows production would embed: per turn one at 1 s, one per 500 ms hop, plus the end-of-turn tail. */
function expectedWindows(vad: Span[]): number {
  let count = 0;
  for (const { startMs, endMs } of vad) {
    const rest = endMs - startMs - 1_000;
    if (rest < 0) continue;
    count += Math.floor(rest / DEFAULT_HOP_MS) + 1 + (rest % DEFAULT_HOP_MS >= DEFAULT_HOP_MS / 2 ? 1 : 0);
  }
  return count;
}

/**
 * Keeps history fixed: assignments are taken in report order and each one only
 * claims time no earlier report covered, so a late mid-turn switch cannot
 * relabel audio a caption line had already seen. Adjacent same-speaker spans merge.
 */
function causalSpans(assignments: Reported[]): Turn[] {
  const spans: Turn[] = [];
  let claimedMs = -Infinity;
  for (const { startMs, endMs, speakerId } of assignments) {
    const from = Math.max(startMs, claimedMs);
    if (endMs <= from) continue;
    claimedMs = Math.max(claimedMs, endMs);
    const last = spans.at(-1);
    if (last && last.speaker === speakerId && from - last.endMs <= 1) last.endMs = endMs;
    else spans.push({ startMs: from, endMs, speaker: speakerId });
  }
  return spans;
}

/**
 * Delay from each true speaker onset to the report that first reflects it.
 * Fresh: first report in a VAD turn the speaker opens. Mid-turn: first report
 * after the onset whose slot differs from the slot reported just before it.
 */
function onsetDelays(reference: Turn[], vad: Span[], assignments: Reported[]): Delays {
  const delays: Delays = { fresh: [], midTurn: [], midTurnNever: 0 };
  const bySpeaker = new Map<string, Span[]>();
  for (const turn of [...reference].sort((a, b) => a.startMs - b.startMs)) {
    const spans = bySpeaker.get(turn.speaker) ?? [];
    const last = spans.at(-1);
    if (last && turn.startMs - last.endMs < BRIDGE_MS) last.endMs = Math.max(last.endMs, turn.endMs);
    else spans.push({ startMs: turn.startMs, endMs: turn.endMs });
    bySpeaker.set(turn.speaker, spans);
  }
  for (const spans of bySpeaker.values()) {
    for (const { startMs: onset } of spans) {
      const turn = vad.find((span) => span.startMs <= onset && onset < span.endMs);
      if (!turn) continue;
      const inTurn = assignments.filter((a) => a.endMs > turn.startMs && a.startMs < turn.endMs + CHUNK_MS && a.reportedAtMs >= turn.startMs);
      if (onset === turn.startMs) {
        const first = inTurn.find((a) => a.endMs > onset);
        if (first) delays.fresh.push(first.reportedAtMs - onset);
        continue;
      }
      const before = inTurn.filter((a) => a.reportedAtMs <= onset).at(-1);
      const flip = inTurn.find((a) => a.reportedAtMs > onset && a.speakerId !== before?.speakerId);
      if (flip) delays.midTurn.push(flip.reportedAtMs - onset);
      else delays.midTurnNever += 1;
    }
  }
  return delays;
}

function describe(values: number[]): string {
  if (values.length === 0) return "n/a";
  const sorted = [...values].sort((a, b) => a - b);
  const at = (fraction: number) => sorted[Math.min(sorted.length - 1, Math.floor(fraction * sorted.length))]!;
  return `n=${sorted.length} median ${at(0.5)} p90 ${at(0.9)} max ${sorted.at(-1)}`;
}

function toRttm(clip: string, spans: Turn[]): string {
  return spans
    .map(({ startMs, endMs, speaker }) => `SPEAKER ${clip} 1 ${(startMs / 1000).toFixed(3)} ${((endMs - startMs) / 1000).toFixed(3)} <NA> <NA> ${speaker} <NA> <NA>\n`)
    .join("");
}

function readRttm(text: string): Turn[] {
  return text.split("\n").map((line) => line.trim().split(/\s+/)).filter((p) => p[0] === "SPEAKER" && p.length >= 8)
    .map((p) => ({ startMs: Number(p[3]) * 1000, endMs: (Number(p[3]) + Number(p[4])) * 1000, speaker: p[7]! }));
}

/** Minimal RIFF reader for 16 kHz mono PCM16; anything else is rejected. */
function readWavPcm16(bytes: Buffer): Int16Array {
  if (bytes.toString("ascii", 0, 4) !== "RIFF" || bytes.toString("ascii", 8, 12) !== "WAVE") throw new Error("Not a RIFF/WAVE file");
  let offset = 12;
  let ok = false;
  while (offset + 8 <= bytes.length) {
    const id = bytes.toString("ascii", offset, offset + 4);
    const size = bytes.readUInt32LE(offset + 4);
    const body = offset + 8;
    if (id === "fmt ") {
      ok = bytes.readUInt16LE(body + 2) === 1 && bytes.readUInt32LE(body + 4) === 16_000 && bytes.readUInt16LE(body + 14) === 16;
    } else if (id === "data") {
      if (!ok) throw new Error("Need 16 kHz mono PCM16");
      const end = Math.min(bytes.length, body + size);
      const samples = new Int16Array(Math.floor((end - body) / 2));
      for (let index = 0; index < samples.length; index += 1) samples[index] = bytes.readInt16LE(body + index * 2);
      return samples;
    }
    offset = body + size + (size % 2);
  }
  throw new Error("WAV file has no data chunk");
}
