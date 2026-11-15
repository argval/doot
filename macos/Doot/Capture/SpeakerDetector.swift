import AVFoundation
import CoreML
import FluidAudio
import Foundation
import os

/// The speaker model that the user downloads in Settings (`SpeakerModelStore`): the 8-bit
/// Nemotron 3 build. It reads 2.56 s of audio per step, so labels come up to about 3 s late.
enum SpeakerModel {
  static let config = Nemotron3Config.preset(named: "fast32-split-w8a8")!
  static let sampleRate = 16_000

  static func load(from directory: URL) async throws -> Nemotron3Diarizer {
    Nemotron3Diarizer(config: config, models: try await Nemotron3Models.load(config: config, directory: directory))
  }
}

/// A span where one speaker talked, in the model's 10 ms frames. Speakers count from 1 in the
/// order the model first heard them.
struct SpeakerTurn: Equatable, Sendable {
  let speaker: UInt8
  let startFrame: Int
  let endFrame: Int

  /// `probabilities` holds one value per speaker for each frame, frame after frame. A speaker
  /// talks in a frame when the value is above one half. Frame numbers start at `firstFrame`.
  static func turns(probabilities: [Float], speakers: Int, firstFrame: Int) -> [SpeakerTurn] {
    guard speakers > 0 else { return [] }
    let frames = probabilities.count / speakers
    var turns: [SpeakerTurn] = []
    for speaker in 0..<speakers {
      var start: Int?
      for frame in 0...frames {
        let talks = frame < frames && probabilities[frame * speakers + speaker] > 0.5
        if talks, start == nil { start = frame }
        if !talks, let from = start {
          turns.append(SpeakerTurn(speaker: UInt8(speaker + 1), startFrame: firstFrame + from, endFrame: firstFrame + frame))
          start = nil
        }
      }
    }
    return turns
  }
}

/// Tests replace the speaker model.
protocol SpeakerInput: Sendable {
  func push(_ samples: [Float], sampleRate: UInt32)
  func finish() async
  func cancel()
}

enum SpeakerError: LocalizedError {
  case audioFormat
  var errorDescription: String? { "The speaker model cannot read this audio format." }
}

/// What the speaker model found. Times are how long ago, counted from the newest audio pushed.
enum SpeakerReport: Equatable, Sendable {
  /// One speaker talked in this span.
  case turn(speaker: UInt8, startAgoMs: UInt32, endAgoMs: UInt32)
  /// Every turn up to this time has been reported.
  case covered(agoMs: UInt32)
}

/// Runs the speaker model on one worker and reports who talked, up to about 3 s after the
/// audio. A full queue loses its oldest audio, so capture never waits for the model.
final class SpeakerDetector: SpeakerInput, @unchecked Sendable {
  typealias OnReport = @Sendable (SpeakerReport) -> Void

  private let queue = AudioChunkQueue(capacity: 128)
  private let lock = NSLock()
  private var resampler: Resampler?
  /// 16 kHz frames pushed so far. The worker reads it to know how old a turn is.
  private let pushed = OSAllocatedUnfairLock(initialState: UInt64(0))
  private let onError: @Sendable (any Error) -> Void
  private let task: Task<Void, Never>

  init(directory: URL, onReport: @escaping OnReport, onError: @escaping @Sendable (any Error) -> Void) {
    self.onError = onError
    let (queue, pushed) = (queue, pushed)
    task = Task.detached {
      do {
        let diarizer = try await SpeakerModel.load(from: directory)
        let rate = Double(SpeakerModel.sampleRate)
        var fed: UInt64 = 0
        var frames = 0
        // Seconds of audio the queue dropped. The model's clock is behind the pushed audio by this much.
        var lost = 0.0
        func report(_ results: [Nemotron3ChunkResult]) {
          for result in results {
            let turns = SpeakerTurn.turns(
              probabilities: result.probabilities, speakers: result.numSpeakers, firstFrame: frames)
            frames += result.frameCount
            let now = Double(pushed.withLock { $0 }) / rate
            let ago = { (frame: Int) in UInt32(max(0, (now - lost - Double(frame) / 100) * 1_000).rounded()) }
            for turn in turns {
              onReport(.turn(speaker: turn.speaker, startAgoMs: ago(turn.startFrame), endAgoMs: ago(turn.endFrame)))
            }
            onReport(.covered(agoMs: ago(frames)))
          }
        }
        while let chunk = await queue.next() {
          lost = Double(chunk.startFrame - fed) / rate
          diarizer.appendAudio(chunk.samples)
          fed += UInt64(chunk.samples.count)
          report(try diarizer.processBufferedAudio())
        }
        // A finished queue still owes the last second of turns. A cancelled one owes nothing.
        if !Task.isCancelled { report(try diarizer.finishStream()) }
      } catch {
        queue.cancel()
        onError(error)
      }
    }
  }

  /// Audio at the capture rate. Only the capture worker calls this.
  func push(_ samples: [Float], sampleRate: UInt32) {
    let converted: [Float]? = lock.withLock {
      if resampler?.rate != sampleRate { resampler = Resampler(rate: sampleRate) }
      return resampler?.convert(samples)
    }
    guard let converted else {
      cancel()
      onError(SpeakerError.audioFormat)
      return
    }
    queue.push(converted)
    pushed.withLock { $0 += UInt64(converted.count) }
  }

  /// Waits for the turns of the audio already pushed.
  func finish() async {
    queue.finish()
    await task.value
  }

  func cancel() { queue.cancel(); task.cancel() }

  deinit { queue.cancel(); task.cancel() }
}

/// Converts mono audio to 16 kHz. One converter serves one input rate, so its filter state
/// continues from chunk to chunk.
private final class Resampler {
  let rate: UInt32
  private let input: AVAudioFormat
  private let output: AVAudioFormat
  private let converter: AVAudioConverter?

  init?(rate: UInt32) {
    guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false),
      let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(SpeakerModel.sampleRate), channels: 1, interleaved: false)
    else { return nil }
    self.rate = rate
    self.input = input
    self.output = output
    converter = rate == UInt32(SpeakerModel.sampleRate) ? nil : AVAudioConverter(from: input, to: output)
    if rate != UInt32(SpeakerModel.sampleRate), converter == nil { return nil }
  }

  func convert(_ samples: [Float]) -> [Float]? {
    guard let converter, !samples.isEmpty else { return samples }
    let capacity = AVAudioFrameCount(Double(samples.count) * output.sampleRate / input.sampleRate) + 64
    guard let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
      let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity),
      let sourceData = source.floatChannelData else { return nil }
    source.frameLength = source.frameCapacity
    samples.withUnsafeBufferPointer { sourceData[0].update(from: $0.baseAddress!, count: $0.count) }
    var given = false
    var error: NSError?
    let status = converter.convert(to: result, error: &error) { _, state in
      // One chunk per call. "No data now" keeps the converter open for the next chunk.
      if given { state.pointee = .noDataNow; return nil }
      given = true
      state.pointee = .haveData
      return source
    }
    guard status != .error, error == nil, let resultData = result.floatChannelData else { return nil }
    return Array(UnsafeBufferPointer(start: resultData[0], count: Int(result.frameLength)))
  }
}
