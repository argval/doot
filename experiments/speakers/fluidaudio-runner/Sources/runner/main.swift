// Streams 16 kHz WAV clips through FluidAudio's live diarization API in 100 ms pieces and writes
// one RTTM per clip. It also records, per output frame, how much audio had been fed when the frame
// was emitted, so the real label delay can be measured.
//
//   runner nemotron3 <modelsDir> <outDir> <clip.wav>...   (Nemotron3Config.low)
//   runner sortformer <modelsDir> <outDir> <clip.wav>...  (SortformerConfig.balancedV2_1)
//   runner plan <model.mlmodelc>                          (CoreML compute-device plan per op)
import CoreML
import FluidAudio
import Foundation

let sampleRate = 16_000.0
let pieceSamples = 1600  // 100 ms per append, like a microphone tap
/// FA_COMPUTE=ane|gpu|cpu overrides the package default (.all) to see which engine can carry the model.
let computeUnits: MLComputeUnits =
    ["ane": .cpuAndNeuralEngine, "gpu": .cpuAndGPU, "cpu": .cpuOnly][ProcessInfo.processInfo.environment["FA_COMPUTE"] ?? ""] ?? .all

/// One streamed clip: per-frame emit time (seconds of audio fed; -1 = emitted by the end-of-stream flush) and segments.
struct Run {
    var frameSeconds: Double
    var emitAt: [Double]
    var segments: [(start: Double, end: Double, speaker: Int)]
    var revisedFrames = 0
}

/// Nemotron 3: appendAudio + processBufferedAudio per piece, finishStream at the end; segments use the package defaults.
func runNemotron(_ diarizer: Nemotron3Diarizer, _ audio: [Float]) throws -> Run {
    diarizer.reset()
    var probs: [Float] = []
    var emitAt: [Double] = []
    var offset = 0
    while offset < audio.count {
        let end = min(offset + pieceSamples, audio.count)
        diarizer.appendAudio(Array(audio[offset..<end]))
        offset = end
        for r in try diarizer.processBufferedAudio() {
            probs += r.probabilities
            emitAt += repeatElement(Double(offset) / sampleRate, count: r.frameCount)
        }
    }
    for r in try diarizer.finishStream() {
        probs += r.probabilities
        emitAt += repeatElement(-1, count: r.frameCount)
    }
    let segments = Nemotron3Diarizer.segments(probabilities: probs, frameCount: emitAt.count)
        .map { (Double($0.startSeconds), Double($0.endSeconds), $0.speakerIndex) }
    return Run(frameSeconds: 0.01, emitAt: emitAt, segments: segments)
}

/// Sortformer: process(samples:) per piece, finalizeSession at the end; segments come from the package timeline.
/// Also counts finalized frames whose value in the final timeline differs from what was first emitted.
func runSortformer(_ models: SortformerModels, _ config: SortformerConfig, _ audio: [Float]) throws -> Run {
    let diarizer = SortformerDiarizer(config: config)  // timelineConfig: .sortformerDefault
    diarizer.initialize(models: models)
    var streamed: [Float] = []
    var emitAt: [Double] = []
    var offset = 0
    while offset < audio.count {
        let end = min(offset + pieceSamples, audio.count)
        let update = try diarizer.process(samples: audio[offset..<end])
        offset = end
        if let chunk = update?.chunkResult {
            streamed += chunk.finalizedPredictions
            emitAt += repeatElement(Double(offset) / sampleRate, count: chunk.finalizedFrameCount)
        }
    }
    if let chunk = try diarizer.finalizeSession()?.chunkResult {
        streamed += chunk.finalizedPredictions
        emitAt += repeatElement(-1, count: chunk.finalizedFrameCount)
    }
    let timeline = diarizer.timeline
    let final = timeline.finalizedPredictions
    let n = config.numSpeakers
    var revised = abs(final.count - streamed.count) / n
    for f in 0..<(min(final.count, streamed.count) / n) where (0..<n).contains(where: { final[f * n + $0] != streamed[f * n + $0] }) {
        revised += 1
    }
    let segments = timeline.speakers.values.flatMap(\.finalizedSegments)
        .map { (Double($0.startTime), Double($0.endTime), $0.speakerIndex) }
    return Run(frameSeconds: Double(config.frameDurationSeconds), emitAt: emitAt, segments: segments, revisedFrames: revised)
}

func writeRTTM(_ run: Run, clip: String, to url: URL) throws {
    let lines = run.segments.sorted { $0.start < $1.start }.map {
        String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> speaker_%d <NA> <NA>", clip, $0.start, $0.end - $0.start, $0.speaker)
    }
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
}

/// Prints how many ops CoreML plans for each compute device (macOS 14.4+ MLComputePlan).
func printPlan(_ path: String) async throws {
    let config = MLModelConfiguration()
    config.computeUnits = computeUnits
    let plan = try await MLComputePlan.load(contentsOf: URL(fileURLWithPath: path), configuration: config)
    var counts: [String: Int] = [:]
    func walk(_ structure: MLModelStructure) {
        switch structure {
        case .program(let program):
            for function in program.functions.values {
                for op in function.block.operations {
                    let device = plan.deviceUsage(for: op)?.preferred
                    let name: String
                    switch device {
                    case .some(.cpu): name = "CPU"
                    case .some(.gpu): name = "GPU"
                    case .some(.neuralEngine): name = "NeuralEngine"
                    case .some: name = "other"
                    case .none: name = "none(const/IO)"
                    }
                    counts[name, default: 0] += 1
                }
            }
        case .pipeline(let pipeline):
            pipeline.subModels.forEach(walk)
        case .neuralNetwork:
            counts["neuralNetwork(no per-op plan)", default: 0] += 1
        default:
            counts["unknown", default: 0] += 1
        }
    }
    walk(plan.modelStructure)
    print(path, counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("usage: runner nemotron3|sortformer <modelsDir> <outDir> <wav>... | runner plan <mlmodelc>\n", stderr)
    exit(2)
}
if args[1] == "plan" {
    try await printPlan(args[2])
    exit(0)
}
let modelsDir = URL(fileURLWithPath: args[2])
let outDir = URL(fileURLWithPath: args[3])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let loadStart = Date()
var nemotron: Nemotron3Diarizer?
var sortformer: (SortformerModels, SortformerConfig)?
switch args[1] {
case "nemotron3":
    let config = Nemotron3Config.low
    let models = try await Nemotron3Models.load(config: config, directory: modelsDir, computeUnits: computeUnits)
    nemotron = Nemotron3Diarizer(config: config, models: models)
case "sortformer":
    let config = SortformerConfig.balancedV2_1
    let mlConfig = MLModelConfiguration()
    mlConfig.computeUnits = ProcessInfo.processInfo.environment["FA_COMPUTE"] == nil ? SortformerModels.recommendedComputeUnits(for: config) : computeUnits
    let url = modelsDir.appendingPathComponent((ModelNames.Sortformer.bundle(for: config)! as NSString).lastPathComponent)
    sortformer = (try SortformerModels(config: config, main: MLModel(contentsOf: url, configuration: mlConfig)), config)
default:
    fputs("unknown system \(args[1])\n", stderr)
    exit(2)
}
print(String(format: "# model load %.2f s", Date().timeIntervalSince(loadStart)))
print("clip\taudio_s\twall_s\tRTF\tRTFx\tlag_max_s\tlag_min_s\tlag_mean_s\tflushed_frames\tspeakers\tsegments\trevised_frames")

for path in args.dropFirst(4) {
    let clip = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    let audio = try AudioConverter().resampleAudioFile(path: path)
    let duration = Double(audio.count) / sampleRate
    let start = Date()
    let run = try nemotron.map { try runNemotron($0, audio) } ?? runSortformer(sortformer!.0, sortformer!.1, audio)
    let wall = Date().timeIntervalSince(start)
    try writeRTTM(run, clip: clip, to: outDir.appendingPathComponent(clip + ".rttm"))
    // Delay of a frame = audio fed when it was emitted - end time of the frame.
    let lags = run.emitAt.enumerated().filter { $0.element >= 0 }.map { $0.element - Double($0.offset + 1) * run.frameSeconds }
    print(
        String(
            format: "%@\t%.1f\t%.2f\t%.4f\t%.1f\t%.3f\t%.3f\t%.3f\t%d\t%d\t%d\t%d", clip, duration, wall, wall / duration,
            duration / wall, lags.max() ?? 0, lags.min() ?? 0, lags.reduce(0, +) / Double(max(lags.count, 1)),
            run.emitAt.count - lags.count, Set(run.segments.map(\.speaker)).count, run.segments.count, run.revisedFrames))
    fflush(stdout)
}
