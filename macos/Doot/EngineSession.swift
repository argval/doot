import AVFoundation
import AudioToolbox
import DootCore
import Foundation

extension EngineSettings {
  /// The cloud service's name in progress and error messages.
  var serviceName: String {
    switch service {
    case .gemini: "Gemini Live"
    case .sarvam: "Sarvam"
    case .openAi: "OpenAI Realtime"
    }
  }
}

enum SessionError: LocalizedError {
  case cancelled
  case failed(String)
  /// Core Audio refused to create the capture. macOS may report a denied permission this way.
  case audioAccess(String)
  /// A setting must change first, for example a missing language download. Retry cannot help.
  case settings(String)

  var errorDescription: String? {
    switch self {
    case .cancelled: return "Stopped."
    case .failed(let message), .audioAccess(let message), .settings(let message): return message
    }
  }
}

/// Percentiles of the latest caption lag samples, ready to show.
struct CaptionLagSummary: Equatable, Sendable {
  /// Fewer samples make a percentile meaningless.
  static let minimumSamples = 3
  var p50Milliseconds: Double?
  var p95Milliseconds: Double?
  var count = 0
  /// Median of the newest `recentSamples` samples; `nil` with fewer than `minimumSamples`.
  var recentMedianMilliseconds: Double?

  static let recentSamples = 5
  /// The overlay's late note shows at a recent median of this much or more…
  static let lateShowMilliseconds = 3_000.0
  /// …and hides below this, so a median near 3 s does not make it flicker.
  static let lateHideMilliseconds = 2_500.0

  /// Whole seconds for the overlay's "Captions about N s behind" note, or `nil` to hide it.
  /// `showing` says whether the note shows now: it keeps showing down to `lateHideMilliseconds`.
  func lateSeconds(showing: Bool) -> Int? {
    guard let median = recentMedianMilliseconds,
      median >= (showing ? Self.lateHideMilliseconds : Self.lateShowMilliseconds) else { return nil }
    return Int((median / 1_000).rounded())
  }

  var text: String {
    guard count >= Self.minimumSamples, let p50 = p50Milliseconds, let p95 = p95Milliseconds else {
      return "Not enough data yet · \(count) of \(Self.minimumSamples) samples"
    }
    return String(format: "p50 %.1f s · p95 %.1f s · %d samples", p50 / 1_000, p95 / 1_000, count)
  }
}

/// Rolling caption lag. A sample is the time from an audible onset to the first text of the next
/// new segment. Callers pass times in nanoseconds, so this type reads no clock.
struct CaptionLagWindow: Equatable, Sendable {
  static let capacity = 40
  /// An onset is the first audible sample after this much quiet.
  static let quietNanoseconds: UInt64 = 700_000_000
  /// A longer lag is a missed match, not a sample.
  static let maxLagNanoseconds: UInt64 = 15_000_000_000

  private(set) var samples: [Double] = []
  private(set) var firstSampleMilliseconds: Double?
  private var lastAudible: UInt64?
  private var onset: UInt64?
  private var newestSegment: UInt64?

  var summary: CaptionLagSummary {
    let recent = Array(samples.suffix(CaptionLagSummary.recentSamples))
    return CaptionLagSummary(
      p50Milliseconds: Self.percentile(0.5, of: samples), p95Milliseconds: Self.percentile(0.95, of: samples),
      count: samples.count,
      recentMedianMilliseconds: recent.count >= CaptionLagSummary.minimumSamples ? Self.percentile(0.5, of: recent) : nil)
  }

  /// Notes the first and last audible time of one captured chunk. A newer onset replaces an unused one.
  mutating func recordAudible(first: UInt64, last: UInt64) {
    let afterQuiet = lastAudible.map { first >= $0 && first - $0 >= Self.quietNanoseconds } ?? true
    if afterQuiet { onset = first }
    lastAudible = max(last, lastAudible ?? 0)
  }

  /// Call for each text event. Only the first text of a segment newer than all earlier ones counts.
  /// Returns the new sample in milliseconds. Each onset makes at most one sample.
  @discardableResult
  mutating func recordText(segment: UInt64, at now: UInt64) -> Double? {
    if let newestSegment, segment <= newestSegment { return nil }
    newestSegment = segment
    // Text before the onset belongs to earlier sound. Keep the onset for a later segment.
    guard let start = onset, now >= start else { return nil }
    onset = nil
    guard now - start <= Self.maxLagNanoseconds else { return nil }
    let milliseconds = Double(now - start) / 1_000_000
    samples.append(milliseconds)
    if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
    if firstSampleMilliseconds == nil { firstSampleMilliseconds = milliseconds }
    return milliseconds
  }

  /// Forgets the open onset. A pause calls this, so paused time never becomes a lag sample.
  mutating func clearOnset() {
    onset = nil
    lastAudible = nil
  }

  /// Nearest-rank percentile: the value at rank `ceil(fraction * count)`.
  private static func percentile(_ fraction: Double, of samples: [Double]) -> Double? {
    guard !samples.isEmpty else { return nil }
    let sorted = samples.sorted()
    let rank = Int((fraction * Double(sorted.count)).rounded(.up))
    return sorted[min(max(rank, 1), sorted.count) - 1]
  }
}

/// What the capture worker lends to the UI once the engine exists. Both calls are safe from any
/// thread: `setPaused` never blocks, and `sentSeconds` stays valid after the engine stops.
struct EngineControl: Sendable {
  var setPaused: @Sendable (Bool) -> Void
  var sentSeconds: @Sendable () -> Double
}

/// Tracks callback order on the Rust dispatcher thread before the UI receives events.
/// Order checks cover the newest `trackedSegments` segments and keep only `maxProblems`
/// messages, so memory stays bounded over multi-hour sessions. Events for a segment that
/// was already evicted are not checked.
final class EventJournal: CaptionListener, @unchecked Sendable {
  static let trackedSegments = 512
  static let maxProblems = 20
  /// Cues waiting for their event, and cue segments the UI may still ask about.
  static let trackedCues = trackedSegments

  private struct Segment {
    var opened = false
    var sourceFinal = false
    var translationFinal = false
    var revision: UInt32 = 0
  }

  /// waiting → listening ⇄ paused → finished. Finished retains usage without the engine.
  private enum ControlState {
    case waiting, listening(EngineControl), paused(EngineControl), finished(Double)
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
  private var lastError: String?
  private var stopped = false
  private var noSignalHandler: (@Sendable (Bool) -> Void)?
  private var lag = CaptionLagWindow()
  private var control = ControlState.waiting
  private var pendingCues: [String] = []
  private var cueSegments: [UInt64] = []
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
    case .sourcePartial(let segment, let head, let tail):
      update(segment) { state in
        if state.sourceFinal { addProblem("Partial after source final for #\(segment)") }
        state.opened = true
      }
      let note = lagNote(segment, hasText: !head.isEmpty || !tail.isEmpty)
      description = "SourcePartial #\(segment)  \(head)\(tail.isEmpty ? "" : " ⟨\(tail)⟩")\(note)"
    case .sourceFinal(let segment, let text):
      update(segment) { state in
        if state.sourceFinal { addProblem("Duplicate source final for #\(segment)") }
        state.opened = true
        state.sourceFinal = true
      }
      sawSourceFinal = true
      let note = !text.isEmpty && takeCue(segment, text) ? "  [sound cue]" : lagNote(segment, hasText: !text.isEmpty)
      description = "SourceFinal #\(segment)  \(text)\(note)"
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
      // With translation on, a cue arrives as a first and final translation.
      let cue = status == .final && revision == 1 && takeCue(segment, head)
      let note = cue ? "  [sound cue]" : lagNote(segment, hasText: !head.isEmpty || !tail.isEmpty)
      description =
        "Translation #\(segment) r\(revision) \(status)  \(head)\(tail.isEmpty ? "" : " ⟨\(tail)⟩")\(note)"
    case .speaker(let segment, let speaker):
      description = "Speaker #\(segment)  \(speaker)"
    case .context(let title, let names):
      description = "Context  \(title)  (\(names) names)"
    case .status(let message):
      connected = connected || message == connectedStatus()
      description = "Status  \(message)"
    case .error(let message):
      errors += 1
      if Self.isFatal(message) { lastError = message }
      description = "Error  \(message)"
    case .account(let problem):
      // The core stopped for good, like a fatal error.
      let message = Self.accountMessage(problem)
      errors += 1
      lastError = message
      description = "Account  \(message)"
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

  /// Must hold `lock`. Feeds the first text of a new segment to the lag window.
  /// Returns a log note when this text made a sample.
  private func lagNote(_ segment: UInt64, hasText: Bool) -> String {
    guard hasText else { return "" }
    let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
    guard let milliseconds = lag.recordText(segment: segment, at: now) else { return "" }
    return String(format: "  [caption lag %.0f ms from audible onset]", milliseconds)
  }

  /// Must hold `lock`. True when `text` is a cue that the host announced with `expectCue`.
  /// A cue is not speech, so it makes no lag sample.
  private func takeCue(_ segment: UInt64, _ text: String) -> Bool {
    guard let index = pendingCues.firstIndex(of: text) else { return false }
    pendingCues.remove(at: index)
    cueSegments.append(segment)
    if cueSegments.count > Self.trackedCues { cueSegments.removeFirst() }
    return true
  }

  /// The capture worker calls this just before it gives a sound cue to an engine.
  func expectCue(_ text: String) {
    lock.lock()
    defer { lock.unlock() }
    pendingCues.append(text)
    if pendingCues.count > Self.trackedCues { pendingCues.removeFirst() }
  }

  /// True when the segment is a sound cue. The UI keeps its notice for a cue.
  func isCue(segment: UInt64) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return cueSegments.contains(segment)
  }

  /// Number of segments with live order state. Tests use it to check the bound.
  var trackedSegmentCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return segments.count
  }

  /// Feeds audible onsets to the lag window. Audible means a sample at or above -40 dBFS.
  /// This is an audible-onset proxy, not a speech detector.
  func recordCapturedAudio(_ samples: [Float], nanoseconds: UInt64, sampleRate: UInt32) {
    guard sampleRate > 0, let first = samples.firstIndex(where: { abs($0) >= 0.01 }),
      let last = samples.lastIndex(where: { abs($0) >= 0.01 })
    else { return }
    func time(_ index: Int) -> UInt64 { nanoseconds + UInt64(Double(index) / Double(sampleRate) * 1_000_000_000) }
    lock.lock()
    defer { lock.unlock() }
    // Audio heard while paused is not sent, so it must not start a lag sample.
    if case .paused = control { return }
    lag.recordAudible(first: time(first), last: time(last))
  }

  /// The worker calls this once the engine exists. Tests call it to fake an engine.
  func attach(_ control: EngineControl) {
    lock.lock()
    self.control = .listening(control)
    lock.unlock()
  }

  /// Pauses or resumes sending audio. Does nothing before `attach`, so the flag stays false.
  func setPaused(_ value: Bool) {
    lock.lock()
    let active: EngineControl
    switch control {
    case .listening(let engine), .paused(let engine): active = engine
    default:
      lock.unlock()
      return
    }
    control = value ? .paused(active) : .listening(active)
    if value { lag.clearOnset() }
    lock.unlock()
    active.setPaused(value)
  }

  var isPaused: Bool {
    lock.lock()
    defer { lock.unlock() }
    if case .paused = control { return true }
    return false
  }

  /// Seconds of audio sent to the service in this capture. 0 before `attach`.
  var sentSeconds: Double {
    lock.lock()
    let control = control
    lock.unlock()
    switch control {
    case .listening(let engine), .paused(let engine): return engine.sentSeconds()
    case .finished(let seconds): return seconds
    case .waiting: return 0
    }
  }

  /// Releases the stopped consumer and its listener cycle after retaining the last usage read.
  func detach() {
    let sent = sentSeconds
    lock.withLock { control = .finished(sent) }
  }

  /// Percentiles of the latest lag samples.
  var captionLag: CaptionLagSummary {
    lock.lock()
    defer { lock.unlock() }
    return lag.summary
  }

  /// The first lag sample of this capture. The live and soak tests read it.
  var firstSourceDelayMilliseconds: Double? {
    lock.lock()
    defer { lock.unlock() }
    return lag.firstSampleMilliseconds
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

  /// File workers stop on a service error instead of continuing to consume the file.
  var engineFailure: String? { lock.withLock { lastError } }

  /// True when captions or History cannot continue. The core recovers from its other errors
  /// ("…; retrying in N s", "Connection lost …; reconnecting").
  /// ponytail: matches the core's message prefixes; a `fatal` flag on the core event is the upgrade.
  static func isFatal(_ message: String) -> Bool {
    message.hasPrefix("Captions stopped:") || message.hasPrefix("Could not save this session to History:")
  }
  /// What the user sees when the Doot server stops captions for the account. The only place for these texts.
  static func accountMessage(_ problem: AccountProblem) -> String {
    switch problem {
    case .signInNeeded: "Sign in to Doot to use cloud captions."
    case .noPlan: "This account has no plan."
    case .minutesUsedUp: "The minutes of this period are used up."
    case .replaced: "Captions started on another device with this account."
    }
  }
  var hasFinishedCaption: Bool { lock.withLock { sawSourceFinal } }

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
    progress("Connecting to \(settings.serviceName)…")
    let engine = try Engine(settings: settings, listener: journal)
    defer { engine.stop() }
    let connectionDeadline = Date().addingTimeInterval(15)
    while !journal.isConnected {
      try journal.checkCancellation()
      guard Date() < connectionDeadline else {
        throw SessionError.failed(
          "\(settings.serviceName) did not connect within 15 seconds. Check the key, network, and event log.")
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
