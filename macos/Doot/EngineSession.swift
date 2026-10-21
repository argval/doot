import AVFoundation
import AudioToolbox
import DootCore
import Foundation

enum SessionError: LocalizedError {
  case cancelled
  case failed(String)

  var errorDescription: String? {
    switch self {
    case .cancelled: return "Stopped."
    case .failed(let message): return message
    }
  }
}

/// Tracks callback order on the Rust dispatcher thread before the UI receives events.
final class EventJournal: CaptionListener, @unchecked Sendable {
  private let lock = NSLock()
  private var sequence = 0
  private var connected = false
  private var opened = Set<UInt64>()
  private var finals = Set<UInt64>()
  private var translations = Set<UInt64>()
  private var revisions: [UInt64: UInt32] = [:]
  private var committed: [UInt64: String] = [:]
  private var lastEvent = Date()
  private var problems: [String] = []
  private var errors = 0
  private var stopped = false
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
      if finals.contains(segment) { problems.append("Partial after source final for #\(segment)") }
      opened.insert(segment)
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
      if finals.contains(segment) { problems.append("Duplicate source final for #\(segment)") }
      opened.insert(segment)
      finals.insert(segment)
      description = "SourceFinal #\(segment)  \(text)"
    case .translation(let segment, let head, let tail, let status, let revision):
      if translations.contains(segment) {
        problems.append("Translation after final for #\(segment)")
      }
      if revision != (revisions[segment] ?? 0) + 1 {
        problems.append("Translation revision out of order for #\(segment)")
      }
      revisions[segment] = revision
      if status == .final {
        if !finals.contains(segment) {
          problems.append("Translation before source final for #\(segment)")
        }
        if !tail.isEmpty || head.isEmpty {
          problems.append("Invalid final translation for #\(segment)")
        }
        translations.insert(segment)
      } else {
        if !head.hasPrefix(committed[segment] ?? "") {
          problems.append("Committed text changed for #\(segment)")
        }
        committed[segment] = head
      }
      description =
        "Translation #\(segment) r\(revision) \(status)  \(head)\(tail.isEmpty ? "" : " ⟨\(tail)⟩")"
    case .status(let message):
      connected = connected || message == "ASR connected"
      description = "Status  \(message)"
    case .error(let message):
      errors += 1
      description = "Error  \(message)"
    }
    receive(
      String(format: "%04ld  [%6.2fs]  %@", sequence, Date().timeIntervalSince(start), description))
    receiveEvent?(event)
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

  func cancel() {
    lock.lock()
    stopped = true
    lock.unlock()
  }

  func checkCancellation() throws {
    lock.lock()
    let cancelled = stopped
    lock.unlock()
    if cancelled { throw SessionError.cancelled }
  }

  var isConnected: Bool {
    lock.lock()
    defer { lock.unlock() }
    return connected
  }

  /// Waits for all opened segments and a quiet interval, including final translations.
  func isComplete(translating: Bool) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !finals.isEmpty && opened == finals && (!translating || translations == finals)
      && Date().timeIntervalSince(lastEvent) >= 3
  }

  func verify() throws {
    lock.lock()
    defer { lock.unlock() }
    guard problems.isEmpty else { throw SessionError.failed(problems.joined(separator: "; ")) }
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
    progress("Starting voice detector and connecting…")
    let engine = try Engine(settings: settings, listener: journal)
    defer { engine.stop() }
    let connectionDeadline = Date().addingTimeInterval(15)
    while !journal.isConnected {
      try journal.checkCancellation()
      guard Date() < connectionDeadline else {
        throw SessionError.failed(
          "ASR did not connect within 15 seconds. Check the key, network, and event log.")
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
    // Silence closes the VAD gate so the ASR can finalize the last utterance.
    for _ in 0..<40 { try push([Float](repeating: 0, count: chunkSize)) }
    progress("Waiting for final events…")
    let deadline = Date().addingTimeInterval(45)
    while !journal.isComplete(translating: settings.dstLang != nil) {
      try journal.checkCancellation()
      guard Date() < deadline else {
        throw SessionError.failed("Timed out waiting for final events. See the event log.")
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    try journal.verify()
  }
}
