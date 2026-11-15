// Streams 16 kHz WAV clips through FluidAudio's live diarization API in 100 ms pieces and writes
// one RTTM per clip. It also records, per output frame, how much audio had been fed when the frame
// was emitted, so the real label delay can be measured.
//
//   runner nemotron3[:<preset>] <modelsDir> <outDir> <clip.wav>...  (Nemotron3Config.low, or .preset(named:))
//   runner pyannote:<window>,<step> <modelsDir> <outDir> <clip.wav>...  (DiarizerManager + AudioStream, seconds)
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

/// pyannote + WeSpeaker: AudioStream cuts `window`-second chunks every `step` seconds; each goes through
/// performCompleteDiarization (one DiarizerManager, so its SpeakerManager database persists). Causal rule: from each
/// chunk only the time after everything already written is kept, so a label is never changed after it is written.
/// DiarizerConfig keeps its defaults except chunkDuration = window (whole seconds; otherwise a short chunk is
/// zero-padded to 10 s before WeSpeaker instead of loop-padded). chunkOverlap stays 0: overlap comes from AudioStream.
func runPyannote(_ models: DiarizerModels, window: Double, step: Double, _ audio: [Float]) throws -> Run {
    let diarizer = DiarizerManager(config: DiarizerConfig(chunkDuration: Float(window)))
    diarizer.initialize(models: models)
    let stream = try AudioStream(chunkDuration: window, chunkSkip: step, chunkingStrategy: .useMostRecent)
    var segments: [(start: Double, end: Double, speaker: Int)] = []
    var emitAt: [Double] = []
    var written = 0.0  // labels up to here are final
    func diarize<C: RandomAccessCollection>(_ chunk: C, at start: Double, until end: Double, emitTime: Double) throws
    where C.Element == Float, C.Index == Int {
        // The app must drain per chunk too: without this pool the CoreML outputs pile up (about 2.6 MB per chunk).
        let found = try autoreleasepool { try diarizer.performCompleteDiarization(chunk, atTime: start).segments }
        for s in found {
            let a = max(Double(s.startTimeSeconds), written)
            let b = min(Double(s.endTimeSeconds), end)
            if b > a { segments.append((a, b, Int(s.speakerId) ?? -1)) }
        }
        let frames = Int((end * 100).rounded()) - emitAt.count
        emitAt += repeatElement(emitTime, count: max(frames, 0))
        written = end
    }
    var offset = 0
    while offset < audio.count {
        let end = min(offset + pieceSamples, audio.count)
        try stream.write(from: audio[offset..<end])
        offset = end
        let fed = Double(offset) / sampleRate
        while let (chunk, start) = stream.readChunkIfAvailable() {
            precondition(abs(start + window - fed) < 1e-6, "chunk end \(start + window) != fed \(fed)")
            try diarize(chunk, at: start, until: fed, emitTime: fed)
        }
    }
    // End of stream: the last partial step, from the last `window` seconds of audio.
    let duration = Double(audio.count) / sampleRate
    if duration > written {
        let first = max(0, audio.count - Int(window * sampleRate))
        try diarize(audio[first...], at: Double(first) / sampleRate, until: duration, emitTime: -1)
    }
    return Run(frameSeconds: 0.01, emitAt: emitAt, segments: segments)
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
    fputs("usage: runner nemotron3[:preset]|sortformer|pyannote:<window>,<step> <modelsDir> <outDir> <wav>... | runner plan <mlmodelc>\n", stderr)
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
var pyannote: (models: DiarizerModels, window: Double, step: Double)?
let (system, option) = { (p: [Substring]) in (String(p[0]), p.count > 1 ? String(p[1]) : nil) }(args[1].split(separator: ":", maxSplits: 1))
switch system {
case "nemotron3":
    guard let config = option.map({ Nemotron3Config.preset(named: $0) }) ?? .low else {
        fputs("unknown Nemotron3 preset \(option!)\n", stderr)
        exit(2)
    }
    print("# preset \(option ?? "low"): \(config.modelFileName) splitGraph=\(config.splitGraph) latency \(config.latencySeconds) s")
    let models = try await Nemotron3Models.load(config: config, directory: modelsDir, computeUnits: computeUnits)
    nemotron = Nemotron3Diarizer(config: config, models: models)
case "sortformer":
    let config = SortformerConfig.balancedV2_1
    let mlConfig = MLModelConfiguration()
    mlConfig.computeUnits = ProcessInfo.processInfo.environment["FA_COMPUTE"] == nil ? SortformerModels.recommendedComputeUnits(for: config) : computeUnits
    let url = modelsDir.appendingPathComponent((ModelNames.Sortformer.bundle(for: config)! as NSString).lastPathComponent)
    sortformer = (try SortformerModels(config: config, main: MLModel(contentsOf: url, configuration: mlConfig)), config)
case "pyannote":
    let ws = (option ?? "10,10").split(separator: ",").compactMap { Double($0) }
    guard ws.count == 2 else {
        fputs("pyannote needs :<window>,<step> in seconds\n", stderr)
        exit(2)
    }
    let mlConfig = MLModelConfiguration()
    mlConfig.computeUnits = computeUnits  // package default is .all outside CI
    let models = try DiarizerModels.load(
        localSegmentationModel: modelsDir.appendingPathComponent(ModelNames.Diarizer.segmentationFile),
        localEmbeddingModel: modelsDir.appendingPathComponent(ModelNames.Diarizer.embeddingFile),
        configuration: mlConfig)
    pyannote = (models, ws[0], ws[1])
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
    let run =
        try nemotron.map { try runNemotron($0, audio) }
        ?? pyannote.map { try runPyannote($0.models, window: $0.window, step: $0.step, audio) }
        ?? runSortformer(sortformer!.0, sortformer!.1, audio)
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
