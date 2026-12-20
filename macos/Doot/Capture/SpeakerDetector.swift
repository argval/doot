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

/// One chunk of frame-level speaker probabilities from the diarizer.
struct SpeakerChunkOutput: Sendable {
  let probabilities: [Float]
  let speakers: Int
  let frameCount: Int
}

/// Diarization engine used on `SpeakerDetector`'s worker. Tests substitute an offline fake.
protocol SpeakerDiarizer: AnyObject {
  func appendAudio(_ samples: [Float])
  func processBuffered() throws -> [SpeakerChunkOutput]
  func finish() throws -> [SpeakerChunkOutput]
}

private final class Nemotron3Adapter: SpeakerDiarizer {
  private let diarizer: Nemotron3Diarizer

  init(_ diarizer: Nemotron3Diarizer) { self.diarizer = diarizer }

  func appendAudio(_ samples: [Float]) { diarizer.appendAudio(samples) }

  func processBuffered() throws -> [SpeakerChunkOutput] {
    try diarizer.processBufferedAudio().map {
      SpeakerChunkOutput(probabilities: $0.probabilities, speakers: $0.numSpeakers, frameCount: $0.frameCount)
    }
  }

  func finish() throws -> [SpeakerChunkOutput] {
    try diarizer.finishStream().map {
      SpeakerChunkOutput(probabilities: $0.probabilities, speakers: $0.numSpeakers, frameCount: $0.frameCount)
    }
  }
}

/// Tests replace the speaker model.
protocol SpeakerInput: Sendable {
  func push(_ samples: [Float], sampleRate: UInt32)
  func push(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64)
  func feed(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) async throws
  func finish() async
  func cancel()
}

extension SpeakerInput {
  func push(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) {
    push(samples, sampleRate: sampleRate)
  }

  func feed(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) async throws {
    push(samples, sampleRate: sampleRate, positionMs: positionMs)
  }
}

enum SpeakerError: LocalizedError {
  case audioFormat
  var errorDescription: String? { "The speaker model cannot read this audio format." }
}

/// What the speaker model found. Relative reports count back from the newest audio pushed
/// (cloud routes); timed reports carry absolute positions in ms on the caller's audio timeline
/// (Apple live and file routes).
enum SpeakerReport: Equatable, Sendable {
  /// One speaker talked in this span, relative to the newest audio pushed.
  case turn(speaker: UInt8, startAgoMs: UInt32, endAgoMs: UInt32)
  /// Every turn up to this time has been reported, relative to the newest audio pushed.
  case covered(agoMs: UInt32)
  /// One speaker talked in this span on the absolute audio timeline.
  case timedTurn(speaker: UInt8, startMs: UInt64, endMs: UInt64)
  /// Every turn up to this absolute audio timeline position has been reported.
  case timedCovered(throughMs: UInt64)
}

/// Maps contiguous 16 kHz diarizer samples onto an absolute millisecond timeline across
/// startup offsets, pauses, rate changes, queue drops, and file gaps.
struct SpeakerTimeline: Sendable {
  private struct Segment: Sendable {
    let startSample: UInt64
    let startMs: Double
  }

  /// Forward jumps larger than this start a new anchor, avoiding splits from rounding jitter.
  static let discontinuityToleranceMs = 20.0
  private static let samplesPerFrame: UInt64 = 160
  private static let samplesPerMillisecond = 16.0

  private var segments: [Segment] = []
  private var fedSamples: UInt64 = 0

  /// Records a chunk of 16 kHz samples appended to the diarizer at `positionMs`.
  mutating func append(sampleCount: Int, atMs positionMs: UInt64) {
    guard sampleCount > 0 else { return }
    let actualMs = Double(positionMs)
    if let last = segments.last {
      let expectedMs = last.startMs + Double(fedSamples - last.startSample) / Self.samplesPerMillisecond
      if actualMs > expectedMs + Self.discontinuityToleranceMs {
        segments.append(Segment(startSample: fedSamples, startMs: actualMs))
      }
    } else {
      segments.append(Segment(startSample: fedSamples, startMs: actualMs))
    }
    fedSamples += UInt64(sampleCount)
  }

  /// Converts diarizer turns and coverage through `endFrame` into timed reports. Emits per
  /// contiguous segment so a long pause or file gap settles earlier captions before later turns.
  mutating func report(turns: [SpeakerTurn], throughFrame endFrame: Int) -> [SpeakerReport] {
    guard !segments.isEmpty else { return [] }
    let coveredSample = UInt64(max(0, endFrame)) * Self.samplesPerFrame
    guard coveredSample > 0 else { return [] }
    var out: [SpeakerReport] = []
    for index in 0..<segments.count {
      let segment = segments[index]
      guard segment.startSample < coveredSample else { break }
      let nextStart = index + 1 < segments.count ? segments[index + 1].startSample : UInt64.max
      let segmentCovered = min(coveredSample, nextStart)
      for turn in turns {
        let turnStart = UInt64(max(0, turn.startFrame)) * Self.samplesPerFrame
        let turnEnd = UInt64(max(0, turn.endFrame)) * Self.samplesPerFrame
        let lo = max(turnStart, segment.startSample)
        let hi = min(turnEnd, segmentCovered)
        if hi > lo {
          let startMs = UInt64((segment.startMs + Double(lo - segment.startSample) / Self.samplesPerMillisecond).rounded())
          let endMs = UInt64((segment.startMs + Double(hi - segment.startSample) / Self.samplesPerMillisecond).rounded())
          if endMs > startMs {
            out.append(.timedTurn(speaker: turn.speaker, startMs: startMs, endMs: endMs))
          }
        }
      }
      let throughMs = UInt64((segment.startMs + Double(segmentCovered - segment.startSample) / Self.samplesPerMillisecond).rounded())
      out.append(.timedCovered(throughMs: throughMs))
    }
    while segments.count > 1, segments[1].startSample <= coveredSample {
      segments.removeFirst()
    }
    return out
  }
}

/// Runs the speaker model on one worker and reports who talked, up to about 3 s after the
/// audio. Live `push` drops the oldest audio when full; file `feed` waits so no audio is lost.
final class SpeakerDetector: SpeakerInput, @unchecked Sendable {
  typealias OnReport = @Sendable (SpeakerReport) -> Void
  typealias Loader = @Sendable () async throws -> any SpeakerDiarizer

  private enum Lifecycle { case active, failed, stopped }

  private let queue: AudioChunkQueue
  private let lock = NSLock()
  private var resampler: Resampler?
  /// 16 kHz frames pushed so far. The worker reads it to compute relative ages for cloud routes.
  private let pushed = OSAllocatedUnfairLock(initialState: UInt64(0))
  private let lifecycle = OSAllocatedUnfairLock(initialState: Lifecycle.active)
  private let onError: @Sendable (any Error) -> Void
  private let task: Task<Void, Never>

  convenience init(
    directory: URL, capacity: Int = 128,
    onReport: @escaping OnReport, onError: @escaping @Sendable (any Error) -> Void
  ) {
    self.init(capacity: capacity, load: { Nemotron3Adapter(try await SpeakerModel.load(from: directory)) },
              onReport: onReport, onError: onError)
  }

  init(
    capacity: Int = 128, load: @escaping Loader,
    onReport: @escaping OnReport, onError: @escaping @Sendable (any Error) -> Void
  ) {
    self.onError = onError
    let queue = AudioChunkQueue(capacity: capacity)
    self.queue = queue
    let pushed = pushed
    let lifecycle = lifecycle
    task = Task.detached {
      do {
        let diarizer = try await load()
        let rate = Double(SpeakerModel.sampleRate)
        var fed: UInt64 = 0
        var frames = 0
        // Seconds of audio the queue dropped. The model's clock is behind the pushed audio by this much.
        var lost = 0.0
        var timeline = SpeakerTimeline()
        var timed = false
        func report(_ results: [SpeakerChunkOutput]) {
          for result in results {
            guard result.frameCount > 0 else { continue }
            guard lifecycle.withLock({ $0 == .active }) else { return }
            let turns = SpeakerTurn.turns(
              probabilities: result.probabilities, speakers: result.speakers, firstFrame: frames)
            frames += result.frameCount
            if timed {
              for item in timeline.report(turns: turns, throughFrame: frames) {
                guard lifecycle.withLock({ $0 == .active }) else { return }
                onReport(item)
              }
            } else {
              let now = Double(pushed.withLock { $0 }) / rate
              let ago = { (frame: Int) in UInt32(max(0, (now - lost - Double(frame) / 100) * 1_000).rounded()) }
              for turn in turns {
                onReport(.turn(speaker: turn.speaker, startAgoMs: ago(turn.startFrame), endAgoMs: ago(turn.endFrame)))
              }
              onReport(.covered(agoMs: ago(frames)))
            }
          }
        }
        while let chunk = await queue.next() {
          if let positionMs = chunk.positionMs {
            timed = true
            timeline.append(sampleCount: chunk.samples.count, atMs: positionMs)
          }
          lost = Double(chunk.startFrame - fed) / rate
          diarizer.appendAudio(chunk.samples)
          fed += UInt64(chunk.samples.count)
          report(try diarizer.processBuffered())
        }
        // A finished queue still owes the last second of turns. A cancelled one owes nothing.
        if !Task.isCancelled, lifecycle.withLock({ $0 == .active }) {
          report(try diarizer.finish())
        }
      } catch {
        queue.cancel()
        let notify = lifecycle.withLock { state -> Bool in
          guard state == .active else { return false }
          state = .failed
          return true
        }
        if notify { onError(error) }
      }
    }
  }

  /// Audio at the capture rate without an absolute timeline position (cloud routes).
  func push(_ samples: [Float], sampleRate: UInt32) {
    pushImpl(samples, sampleRate: sampleRate, positionMs: nil)
  }

  /// Audio at the capture rate anchored to `positionMs` on the Apple speech timeline.
  func push(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) {
    pushImpl(samples, sampleRate: sampleRate, positionMs: positionMs)
  }

  /// Lossless file input that waits for queue capacity and anchors audio at `positionMs`.
  /// Returns cleanly after a detector failure so captions continue without speaker labels.
  func feed(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) async throws {
    guard lifecycle.withLock({ $0 == .active }) else { return }
    guard let converted = convert(samples, sampleRate: sampleRate) else {
      fail(SpeakerError.audioFormat)
      return
    }
    do {
      try await queue.feed(converted, positionMs: positionMs)
    } catch is CancellationError {
      if Task.isCancelled { throw CancellationError() }
      return
    }
    pushed.withLock { $0 += UInt64(converted.count) }
  }

  /// Waits for the turns of the audio already pushed or fed.
  func finish() async {
    queue.finish()
    await task.value
    lifecycle.withLock { if $0 == .active { $0 = .stopped } }
  }

  func cancel() {
    lifecycle.withLock { if $0 == .active { $0 = .stopped } }
    queue.cancel()
    task.cancel()
  }

  deinit { queue.cancel(); task.cancel() }

  private func pushImpl(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64?) {
    guard lifecycle.withLock({ $0 == .active }) else { return }
    guard let converted = convert(samples, sampleRate: sampleRate) else {
      fail(SpeakerError.audioFormat)
      return
    }
    queue.push(converted, positionMs: positionMs)
    pushed.withLock { $0 += UInt64(converted.count) }
  }

  private func convert(_ samples: [Float], sampleRate: UInt32) -> [Float]? {
    lock.withLock {
      if resampler?.rate != sampleRate { resampler = Resampler(rate: sampleRate) }
      return resampler?.convert(samples)
    }
  }

  private func fail(_ error: any Error) {
    let notify = lifecycle.withLock { state -> Bool in
      guard state == .active else { return false }
      state = .failed
      return true
    }
    queue.cancel()
    task.cancel()
    if notify { onError(error) }
  }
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
