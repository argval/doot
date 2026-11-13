import Foundation
@preconcurrency import AVFoundation
@preconcurrency import SoundAnalysis

/// Conservative cue policy, ported from the sibling app. Two confident windows confirm a cue.
struct SoundCueFilter: Sendable {
  struct Cue: Equatable, Sendable {
    let label: String
    let startMs: Int
    let endMs: Int
  }
  private struct Candidate: Sendable {
    let label: String
    let start: Int
    var windows: Int
  }
  private struct Active: Sendable {
    let label: String
    var lastMatch: Int
  }
  private var candidate: Candidate?
  private var active: Active?
  private var lastCue: Int?

  mutating func consume(identifier: String, confidence: Double, startMs: Int, endMs: Int) -> Cue? {
    let label: String? = switch identifier {
    case "applause", "clapping": "[applause]"
    case "laughter": "[laughter]"
    case "music": "[music]"
    default: nil
    }
    guard let label, confidence.isFinite, confidence >= 0.85, endMs >= startMs, startMs >= 0 else {
      candidate = nil
      if let active, endMs - active.lastMatch > 3_000 { self.active = nil }
      return nil
    }
    if let active { self.active = Active(label: active.label, lastMatch: endMs) }
    if candidate?.label != label { candidate = Candidate(label: label, start: startMs, windows: 0) }
    candidate!.windows += 1
    guard let candidate, candidate.windows >= 2, active?.label != label,
      lastCue.map({ startMs - $0 >= 8_000 }) ?? true else { return nil }
    active = Active(label: label, lastMatch: endMs)
    lastCue = startMs
    return Cue(label: label, startMs: max(candidate.start, endMs - 5_000), endMs: endMs)
  }
}

enum SoundCueError: LocalizedError {
  case audioFormat, audioChunk
  var errorDescription: String? {
    switch self {
    case .audioFormat: return "Sound cues require mono audio at 8,000–384,000 Hz."
    case .audioChunk: return "Supply sound cue audio in chunks of at most one second."
    }
  }
}

/// Audio analysis runs in one worker. A slow classifier loses old input, never blocks capture.
final class SoundCueDetector: Sendable {
  private let queue: AudioChunkQueue
  private let observer: SoundCueObserver
  private let task: Task<Void, Never>
  private let maximumChunkFrames: Int

  init(sampleRate: Double, onCue: @escaping @Sendable (String) -> Void,
       onTimedCue: (@Sendable (String, UInt64) -> Void)? = nil,
       onError: @escaping @Sendable (any Error) -> Void) throws {
    guard sampleRate.isFinite, (8_000...384_000).contains(sampleRate),
      let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
    else { throw SoundCueError.audioFormat }
    let queue = AudioChunkQueue()
    let observer = SoundCueObserver(onCue: { cue in
      if let onTimedCue { onTimedCue(cue.label, UInt64(cue.startMs)) }
      else { onCue(cue.label) }
    }, onError: onError)
    self.queue = queue
    self.observer = observer
    maximumChunkFrames = Int(sampleRate)
    task = Task.detached {
      let analyzer = SNAudioStreamAnalyzer(format: format)
      do {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: 1, preferredTimescale: 16_000)
        request.overlapFactor = 0.5
        try analyzer.add(request, withObserver: observer)
        while let chunk = await queue.next() {
          guard observer.isEnabled else { queue.cancel(); break }
          guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.samples.count)),
            let data = buffer.floatChannelData else { throw SoundCueError.audioFormat }
          buffer.frameLength = buffer.frameCapacity
          chunk.samples.withUnsafeBufferPointer { data[0].update(from: $0.baseAddress!, count: $0.count) }
          analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(chunk.startFrame))
        }
        analyzer.completeAnalysis()
      } catch { observer.disable(error); queue.cancel() }
    }
  }

  var droppedFrames: UInt64 { queue.droppedFrames }

  func push(_ samples: [Float]) {
    guard samples.count <= maximumChunkFrames else {
      observer.disable(SoundCueError.audioChunk)
      queue.cancel()
      return
    }
    queue.push(samples)
  }

  func finish() async {
    queue.finish()
    await task.value
    observer.close()
  }

  /// Imports wait for the classifier and use its file positions for cue timestamps.
  func feed(_ samples: [Float], positionMs: UInt64) async throws {
    guard samples.count <= maximumChunkFrames else { throw SoundCueError.audioChunk }
    guard observer.isEnabled else { return }
    do {
      try await queue.feed(samples, startFrame: UInt64(Double(positionMs) * Double(maximumChunkFrames) / 1_000))
    } catch {
      if observer.isEnabled { throw error }
    }
  }

  /// Discards stale audio and closes callbacks before a pause or format change is replaced.
  func cancel() { observer.close(); queue.cancel(); task.cancel() }

  deinit { queue.cancel(); task.cancel() }
}

/// SoundAnalysis can call on framework threads. The lock protects the filter and callback gate.
private final class SoundCueObserver: NSObject, SNResultsObserving, @unchecked Sendable {
  private enum State { case enabled, disabled, finished }
  private let lock = NSRecursiveLock()
  private var state = State.enabled
  private var filter = SoundCueFilter()
  private let onCue: @Sendable (SoundCueFilter.Cue) -> Void
  private let onError: @Sendable (any Error) -> Void

  init(onCue: @escaping @Sendable (SoundCueFilter.Cue) -> Void, onError: @escaping @Sendable (any Error) -> Void) {
    self.onCue = onCue
    self.onError = onError
  }

  var isEnabled: Bool { lock.withLock { state == .enabled } }

  func request(_ request: SNRequest, didProduce result: SNResult) {
    guard let result = result as? SNClassificationResult, let best = result.classifications.first else { return }
    let start = result.timeRange.start.seconds * 1_000
    let end = CMTimeRangeGetEnd(result.timeRange).seconds * 1_000
    guard start.isFinite, end.isFinite, start >= 0, end >= start, end < Double(Int.max) else { return }
    lock.withLock {
      guard state == .enabled else { return }
      if let cue = filter.consume(identifier: best.identifier, confidence: best.confidence,
                                  startMs: Int(start.rounded()), endMs: Int(end.rounded())) { onCue(cue) }
    }
  }

  func disable(_ error: any Error) {
    lock.withLock {
      guard state == .enabled else { return }
      state = .disabled
      onError(error)
    }
  }

  func close() { lock.withLock { state = .finished } }
  func request(_ request: SNRequest, didFailWithError error: any Error) { disable(error) }
  func requestDidComplete(_ request: SNRequest) {}
}
