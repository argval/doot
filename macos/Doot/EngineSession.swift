import AVFoundation
import AudioToolbox
import DootCore
import Foundation

enum SessionError: LocalizedError {
  case cancelled
  case failed(String)
  /// Core Audio refused to create the capture. macOS may report a denied permission this way.
  case audioAccess(String)

  var errorDescription: String? {
    switch self {
    case .cancelled: return "Stopped."
    case .failed(let message), .audioAccess(let message): return message
    }
  }
}

/// Tracks callback order on the Rust dispatcher thread before the UI receives events.
/// Order checks cover the newest `trackedSegments` segments and keep only `maxProblems`
/// messages, so memory stays bounded over multi-hour sessions. Events for a segment that
/// was already evicted are not checked.
final class EventJournal: CaptionListener, @unchecked Sendable {
  static let trackedSegments = 512
  static let maxProblems = 20

  private struct Segment {
    var opened = false
    var sourceFinal = false
    var translationFinal = false
    var revision: UInt32 = 0
  }

  private let lock = NSLock()
  private var sequence = 0
  private var connected = false
  private var segments: [UInt64: Segment] = [:]
  private var evictedThrough: UInt64 = 0
  // Evicted segments that never reached a source final keep completion honest.
  private var evictedWithoutSourceFinal = 0
  private var sawSourceFinal = false
  private var lastEvent = Date()
  private var problems: [String] = []
  private var droppedProblems = 0
  private var errors = 0
  private var stopped = false
  private var noSignalHandler: (@Sendable (Bool) -> Void)?
  private var firstAudibleNanoseconds: UInt64?
  private var firstSourceDelay: Double?
  private let start = Date()
  private let receive: @Sendable (String) -> Void
  private let receiveEvent: (@Sendable (CaptionEvent) -> Void)?

  init(
    receiveEvent: (@Sendable (CaptionEvent) -> Void)? = nil,
    receive: @escaping @Sendable (String) -> Void
  ) {
    self.receive = receive
    self.receiveEvent = receiveEvent
  }

  /// Formats events and checks segment and revision invariants in callback order.
  func onEvent(event: CaptionEvent) {
    lock.lock()
    defer { lock.unlock() }
    sequence += 1
    lastEvent = Date()
    let description: String
    switch event {
    case .sourcePartial(let segment, let text):
      update(segment) { state in
        if state.sourceFinal { addProblem("Partial after source final for #\(segment)") }
        state.opened = true
      }
      var delay = ""
      if firstSourceDelay == nil, !text.isEmpty, let onset = firstAudibleNanoseconds {
        let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
        if now >= onset {
          let milliseconds = Double(now - onset) / 1_000_000
          firstSourceDelay = milliseconds
          delay = String(format: "  [first source delay %.0f ms from captured audio onset]", milliseconds)
        }
      }
      description = "SourcePartial #\(segment)  \(text)\(delay)"
    case .sourceFinal(let segment, let text):
      update(segment) { state in
        if state.sourceFinal { addProblem("Duplicate source final for #\(segment)") }
        state.opened = true
        state.sourceFinal = true
      }
      sawSourceFinal = true
      description = "SourceFinal #\(segment)  \(text)"
    case .translation(let segment, let head, let tail, let status, let revision):
      update(segment) { state in
        state.opened = true
        if state.translationFinal { addProblem("Translation after final for #\(segment)") }
        if revision != state.revision + 1 {
          addProblem("Translation revision out of order for #\(segment)")
        }
        state.revision = revision
        if status == .final {
          if !state.sourceFinal { addProblem("Translation before source final for #\(segment)") }
          if !tail.isEmpty || head.isEmpty { addProblem("Invalid final translation for #\(segment)") }
          state.translationFinal = true
        }
      }
      description =
        "Translation #\(segment) r\(revision) \(status)  \(head)\(tail.isEmpty ? "" : " ⟨\(tail)⟩")"
    case .status(let message):
      connected = connected || message == connectedStatus()
      description = "Status  \(message)"
    case .error(let message):
      errors += 1
      description = "Error  \(message)"
    }
    receive(
      String(format: "%04ld  [%6.2fs]  %@", sequence, Date().timeIntervalSince(start), description))
    receiveEvent?(event)
  }

  /// Runs `body` on the segment's state. Must hold `lock`. Evicted segments are skipped.
  private func update(_ id: UInt64, _ body: (inout Segment) -> Void) {
    guard id > evictedThrough || segments[id] != nil else { return }
    var state = segments[id] ?? Segment()
    body(&state)
    segments[id] = state
    while segments.count > Self.trackedSegments, let oldest = segments.keys.min() {
      let gone = segments.removeValue(forKey: oldest)
      evictedThrough = max(evictedThrough, oldest)
      if gone?.opened == true && gone?.sourceFinal == false { evictedWithoutSourceFinal += 1 }
    }
  }

  private func addProblem(_ text: String) {
    if problems.count < Self.maxProblems { problems.append(text) } else { droppedProblems += 1 }
  }

  /// Number of segments with live order state. Tests use it to check the bound.
  var trackedSegmentCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return segments.count
  }

  /// Records the first sample above -40 dBFS. This is an audible-onset proxy, not a speech detector.
  func recordCapturedAudio(_ samples: [Float], nanoseconds: UInt64, sampleRate: UInt32) {
    guard sampleRate > 0, let first = samples.firstIndex(where: { abs($0) >= 0.01 }) else { return }
    lock.lock()
    defer { lock.unlock() }
    if firstAudibleNanoseconds == nil {
      firstAudibleNanoseconds = nanoseconds
        + UInt64(Double(first) / Double(sampleRate) * 1_000_000_000)
    }
  }

  var firstSourceDelayMilliseconds: Double? {
    lock.lock()
    defer { lock.unlock() }
    return firstSourceDelay
  }

  func captureStatus(_ message: String) {
    onEvent(event: .status(message: message))
  }

  /// Called from the capture worker when only digital silence has arrived for a while (true)
  /// or a non-zero sample finally arrives (false).
  func setNoSignalHandler(_ handler: @escaping @Sendable (Bool) -> Void) {
    lock.lock()
    noSignalHandler = handler
    lock.unlock()
  }

  func reportNoSignal(_ suspected: Bool) {
    lock.lock()
    let handler = noSignalHandler
    lock.unlock()
    handler?(suspected)
  }

  func cancel() {
    lock.lock()
    stopped = true
    lock.unlock()
  }

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return stopped
  }

  func checkCancellation() throws {
    if isCancelled { throw SessionError.cancelled }
  }

  var isConnected: Bool {
    lock.lock()
    defer { lock.unlock() }
    return connected
  }

  /// True when every opened segment has its source final and no event came for `quiet` seconds.
  /// A segment may end with a source final and no translation, so the quiet interval stands in
  /// for a translation final.
  func isComplete(quiet: TimeInterval = 3) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard sawSourceFinal, evictedWithoutSourceFinal == 0 else { return false }
    let pending = segments.values.contains { $0.opened && !$0.sourceFinal }
    return !pending && Date().timeIntervalSince(lastEvent) >= quiet
  }

  /// Seconds since the last event, or since the journal was created.
  var secondsSinceLastEvent: TimeInterval {
    lock.lock()
    defer { lock.unlock() }
    return Date().timeIntervalSince(lastEvent)
  }

  func verify() throws {
    lock.lock()
    defer { lock.unlock() }
    guard problems.isEmpty else {
      let more = droppedProblems > 0 ? "; and \(droppedProblems) more" : ""
      throw SessionError.failed(problems.joined(separator: "; ") + more)
    }
    guard errors == 0 else {
      throw SessionError.failed("The engine reported \(errors) error event(s). See the event log.")
    }
  }
}

/// Runs blocking FFI operations and paced WAV reads on a worker thread.
enum WAVSession {
  static func run(
    url: URL, settings: EngineSettings, journal: EventJournal,
    progress: @escaping @Sendable (String) -> Void
  ) throws {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = file.processingFormat
    guard format.sampleRate.isFinite, format.sampleRate >= 1,
      format.sampleRate <= 384_000, format.channelCount > 0, file.length > 0
    else {
      throw SessionError.failed(
        "Choose a non-empty WAV file with audio channels and a sample rate from 1 to 384,000 Hz.")
    }
    let rate = UInt32(format.sampleRate)
    let chunkSize = max(1, Int(rate) / 20)
    guard
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkSize))
    else {
      throw SessionError.failed("Cannot allocate the WAV read buffer.")
    }
    try journal.checkCancellation()
    progress("Connecting to Gemini Live…")
    let engine = try Engine(settings: settings, listener: journal)
    defer { engine.stop() }
    let connectionDeadline = Date().addingTimeInterval(15)
    while !journal.isConnected {
      try journal.checkCancellation()
      guard Date() < connectionDeadline else {
        throw SessionError.failed(
          "Gemini Live did not connect within 15 seconds. Check the key, network, and event log.")
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    progress("Feeding WAV in 50 ms chunks…")
    let clock = ContinuousClock()
    let start = clock.now
    var sent = 0
    func push(_ samples: [Float]) throws {
      try journal.checkCancellation()
      try engine.pushAudio(samples: samples, sampleRate: rate)
      sent += samples.count
      let deadline = start.advanced(by: .seconds(Double(sent) / Double(rate)))
      while clock.now < deadline {
        try journal.checkCancellation()
        Thread.sleep(forTimeInterval: 0.005)
      }
    }
    while file.framePosition < file.length {
      try file.read(into: buffer, frameCount: AVAudioFrameCount(chunkSize))
      guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
        throw SessionError.failed("Cannot decode the WAV as Float32 audio.")
      }
      var mono = [Float](repeating: 0, count: Int(buffer.frameLength))
      for channel in 0..<Int(format.channelCount) {
        for frame in mono.indices {
          mono[frame] += channels[channel][frame] / Float(format.channelCount)
        }
      }
      try push(mono)
    }
    // Trailing silence lets the service end the last utterance.
    for _ in 0..<60 { try push([Float](repeating: 0, count: chunkSize)) }
    progress("Waiting for final events…")
    // Captions trail the audio. After 3 quiet seconds, the stop finishes a caption that is still open.
    let deadline = Date().addingTimeInterval(45)
    while journal.secondsSinceLastEvent < 3 {
      try journal.checkCancellation()
      guard Date() < deadline else {
        throw SessionError.failed("Timed out waiting for final events. See the event log.")
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    engine.stop()
    guard journal.isComplete(quiet: 0) else {
      throw SessionError.failed("A caption did not finish. See the event log.")
    }
    try journal.verify()
  }
}
