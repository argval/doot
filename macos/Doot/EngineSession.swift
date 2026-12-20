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
  private(set) var onset: UInt64?
  private var newestSegment: UInt64?

  var summary: CaptionLagSummary {
    let recent = Array(samples.suffix(CaptionLagSummary.recentSamples))
    return CaptionLagSummary(
      p50Milliseconds: TimingSummary.percentile(0.5, of: samples), p95Milliseconds: TimingSummary.percentile(0.95, of: samples),
      count: samples.count,
      recentMedianMilliseconds: recent.count >= CaptionLagSummary.minimumSamples ? TimingSummary.percentile(0.5, of: recent) : nil)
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
}

/// Percentiles and counts for one bounded, metadata-only timing series.
struct TimingSummary: Equatable, Sendable {
  var p50Milliseconds: Double?
  var p95Milliseconds: Double?
  /// Samples inside the rolling window (at most `TimingWindow.capacity`, or provider window size).
  var windowCount = 0
  /// Total valid samples observed in this session.
  var count = 0

  /// Builds percentiles and counts directly from a snapshot of millisecond samples.
  static func from(milliseconds: [Double]) -> TimingSummary {
    let valid = milliseconds.filter { $0.isFinite && $0 >= 0 }
    return TimingSummary(
      p50Milliseconds: percentile(0.5, of: valid),
      p95Milliseconds: percentile(0.95, of: valid),
      windowCount: valid.count,
      count: valid.count
    )
  }

  /// Nearest-rank percentile: the value at rank `ceil(fraction * count)`.
  static func percentile(_ fraction: Double, of samples: [Double]) -> Double? {
    guard !samples.isEmpty else { return nil }
    let sorted = samples.sorted()
    let rank = Int((fraction * Double(sorted.count)).rounded(.up))
    return sorted[min(max(rank, 1), sorted.count) - 1]
  }

  /// Formats milliseconds: whole ms below 1 s, two-decimal seconds at or above 1 s.
  static func format(_ milliseconds: Double) -> String {
    if milliseconds < 1_000 { return "\(Int(milliseconds.rounded())) ms" }
    return String(format: "%.2f s", milliseconds / 1_000)
  }

  var text: String {
    guard count > 0, let p50 = p50Milliseconds, let p95 = p95Milliseconds else {
      return "No samples"
    }
    let countNote = count == windowCount ? "\(count)" : "\(windowCount)/\(count)"
    return "p50 \(Self.format(p50)) · p95 \(Self.format(p95)) · n=\(countNote)"
  }
}

/// Bounded circular window of duration samples in milliseconds. Stores only numbers, never text.
struct TimingWindow: Equatable, Sendable {
  static let capacity = 40

  private(set) var samples: [Double] = []
  private var nextIndex = 0
  private(set) var count = 0

  /// Appends one finite, non-negative duration sample in milliseconds.
  mutating func record(_ milliseconds: Double) {
    guard milliseconds.isFinite, milliseconds >= 0 else { return }
    if samples.count < Self.capacity {
      samples.append(milliseconds)
    } else {
      samples[nextIndex] = milliseconds
      nextIndex = (nextIndex + 1) % Self.capacity
    }
    count += 1
  }

  var summary: TimingSummary {
    TimingSummary(
      p50Milliseconds: TimingSummary.percentile(0.5, of: samples),
      p95Milliseconds: TimingSummary.percentile(0.95, of: samples),
      windowCount: samples.count,
      count: count
    )
  }
}

/// How a speech segment started relative to recent audio.
enum SpeechRegime: String, CaseIterable, Equatable, Sendable {
  case cold
  case postPause
  case ongoing

  var label: String {
    switch self {
    case .cold: "Cold"
    case .postPause: "Post-pause"
    case .ongoing: "Ongoing"
    }
  }
}

/// Aggregated timing percentiles for one speech regime or all speech segments combined.
struct SpeechRegimeSummary: Equatable, Sendable {
  var segmentCount = 0
  /// Audible onset to first source text. Empty for ongoing speech, which has no silence onset.
  var onsetToFirstSource = TimingSummary()
  var onsetToFirstTranslation = TimingSummary()
  /// Audible onset to first display-link overlay frame proxy. Empty for ongoing speech.
  var onsetToFirstOverlay = TimingSummary()
  /// First source text to first committed source words.
  var firstSourceToStable = TimingSummary()
  /// First source text to first non-empty translation.
  var firstSourceToFirstTranslation = TimingSummary()
  /// Source final to final translation.
  var sourceFinalToFinalTranslation = TimingSummary()
  /// Source final to first speaker label.
  var sourceFinalToSpeaker = TimingSummary()
  /// First text event arrival at journal to first display-link overlay frame proxy.
  var eventToFirstOverlay = TimingSummary()
}

/// Bounded metadata-only timing diagnostics for one capture session.
struct DiagnosticTimingSummary: Equatable, Sendable {
  var captureToWorker = TimingSummary()
  var captureToSend = TimingSummary()
  var overall = SpeechRegimeSummary()
  var cold = SpeechRegimeSummary()
  var postPause = SpeechRegimeSummary()
  var ongoing = SpeechRegimeSummary()

  /// Returns either the combined summary (`nil`) or the breakdown for one speech regime.
  func summary(for regime: SpeechRegime?) -> SpeechRegimeSummary {
    switch regime {
    case nil: overall
    case .cold: cold
    case .postPause: postPause
    case .ongoing: ongoing
    }
  }
}

/// Tracks metadata-only timing milestones per segment and speech regime without reading a clock.
/// Callers pass monotonic host-time nanoseconds and boolean presence flags, never caption text.
struct CaptionTimingTracker: Equatable, Sendable {
  static let trackedSegments = EventJournal.trackedSegments
  /// Longer onset-to-text intervals are treated as missed matches.
  static let maxOnsetLagNanoseconds: UInt64 = CaptionLagWindow.maxLagNanoseconds
  /// Caps capture-to-worker handoff samples so stale or synthetic far-past timestamps are ignored.
  static let maxCaptureToWorkerNanoseconds: UInt64 = 2_000_000_000
  /// Caps segment-internal stage intervals.
  static let maxStageNanoseconds: UInt64 = 60_000_000_000
  /// Caps event-to-overlay presentation proxy intervals.
  static let maxOverlayNanoseconds: UInt64 = 15_000_000_000

  /// Tracks source text progression on one segment so stable words are recorded at most once.
  private enum SourceProgress: Equatable, Sendable {
    case none
    case tentativeOnly(firstSourceAt: UInt64)
    case stabilized(firstSourceAt: UInt64)
    case finalized(firstSourceAt: UInt64?, sourceFinalAt: UInt64)

    var firstSourceAt: UInt64? {
      switch self {
      case .none: nil
      case .tentativeOnly(let time), .stabilized(let time): time
      case .finalized(let time, _): time
      }
    }

    var sourceFinalAt: UInt64? {
      switch self {
      case .finalized(_, let time): time
      case .none, .tentativeOnly, .stabilized: nil
      }
    }
  }

  /// Tracks translation progression on one segment: none → firstRecorded → closed.
  private enum TranslationProgress: Equatable, Sendable {
    case none
    case firstRecorded
    case closed
  }

  private struct SpeechSegment: Equatable, Sendable {
    var regime: SpeechRegime?
    var onsetAt: UInt64?
    var firstTextAt: UInt64?
    var source: SourceProgress = .none
    var translation: TranslationProgress = .none
    var speakerAt: UInt64?
    var overlayPresentedAt: UInt64?
  }

  private enum SegmentTrack: Equatable, Sendable {
    case cue
    case speech(SpeechSegment)
  }

  private struct RegimeWindows: Equatable, Sendable {
    var segmentCount = 0
    var onsetToFirstSource = TimingWindow()
    var onsetToFirstTranslation = TimingWindow()
    var onsetToFirstOverlay = TimingWindow()
    var firstSourceToStable = TimingWindow()
    var firstSourceToFirstTranslation = TimingWindow()
    var sourceFinalToFinalTranslation = TimingWindow()
    var sourceFinalToSpeaker = TimingWindow()
    var eventToFirstOverlay = TimingWindow()

    var summary: SpeechRegimeSummary {
      SpeechRegimeSummary(
        segmentCount: segmentCount,
        onsetToFirstSource: onsetToFirstSource.summary,
        onsetToFirstTranslation: onsetToFirstTranslation.summary,
        onsetToFirstOverlay: onsetToFirstOverlay.summary,
        firstSourceToStable: firstSourceToStable.summary,
        firstSourceToFirstTranslation: firstSourceToFirstTranslation.summary,
        sourceFinalToFinalTranslation: sourceFinalToFinalTranslation.summary,
        sourceFinalToSpeaker: sourceFinalToSpeaker.summary,
        eventToFirstOverlay: eventToFirstOverlay.summary
      )
    }
  }

  private(set) var lag = CaptionLagWindow()
  private var captureToWorker = TimingWindow()
  private var overall = RegimeWindows()
  private var cold = RegimeWindows()
  private var postPause = RegimeWindows()
  private var ongoing = RegimeWindows()
  private var segments: [UInt64: SegmentTrack] = [:]
  private var evictedThrough: UInt64 = 0

  var trackedSegmentCount: Int { segments.count }

  var summary: DiagnosticTimingSummary {
    DiagnosticTimingSummary(
      captureToWorker: captureToWorker.summary,
      captureToSend: TimingSummary(),
      overall: overall.summary,
      cold: cold.summary,
      postPause: postPause.summary,
      ongoing: ongoing.summary
    )
  }

  /// Measures elapsed time from the chunk capture clock to arrival on the capture worker.
  mutating func recordCaptureToWorker(capturedAt: UInt64, receivedAt: UInt64) {
    guard receivedAt >= capturedAt else { return }
    let delta = receivedAt - capturedAt
    guard delta <= Self.maxCaptureToWorkerNanoseconds else { return }
    captureToWorker.record(Double(delta) / 1_000_000)
  }

  mutating func recordAudible(first: UInt64, last: UInt64) {
    lag.recordAudible(first: first, last: last)
  }

  mutating func clearOnset() { lag.clearOnset() }

  /// Marks a sound-cue segment so it cannot claim speech onsets or record speech timings.
  mutating func markCue(segment id: UInt64) {
    guard id > evictedThrough || segments[id] != nil else { return }
    segments[id] = .cue
    trimSegments()
  }

  @discardableResult
  mutating func recordSourcePartial(
    segment id: UInt64, hasCommitted: Bool, hasTentative: Bool, at now: UInt64
  ) -> Double? {
    guard hasCommitted || hasTentative else { return nil }
    return updateSpeech(id) { tracker, speech in
      tracker.recordSource(&speech, id: id, stable: hasCommitted, at: now)
    }
  }

  /// The first stable word can arrive in either a partial or a final.
  private mutating func recordSource(_ speech: inout SpeechSegment, id: UInt64, stable: Bool, at now: UInt64) {
    let regime = ensureSpeechRegime(for: id, segment: &speech, at: now)
    if speech.source == .none {
      if let onset = speech.onsetAt {
        recordDuration(from: onset, to: now, max: Self.maxOnsetLagNanoseconds, for: regime, into: \.onsetToFirstSource)
      }
      speech.source = .tentativeOnly(firstSourceAt: now)
    }
    if stable, case .tentativeOnly(let first) = speech.source {
      speech.source = .stabilized(firstSourceAt: first)
      recordDuration(from: first, to: now, max: Self.maxStageNanoseconds, for: regime, into: \.firstSourceToStable)
    }
  }

  @discardableResult
  mutating func recordSourceFinal(segment id: UInt64, hasText: Bool, at now: UInt64) -> Double? {
    updateSpeech(id) { tracker, speech in
      guard speech.source.sourceFinalAt == nil else { return }
      if hasText { tracker.recordSource(&speech, id: id, stable: true, at: now) }
      speech.source = .finalized(firstSourceAt: speech.source.firstSourceAt, sourceFinalAt: now)
    }
  }

  @discardableResult
  mutating func recordTranslation(
    segment id: UInt64, hasText: Bool, status: TranslationStatus, at now: UInt64
  ) -> Double? {
    updateSpeech(id) { tracker, speech in
      guard speech.translation != .closed else { return }
      if status == .unavailable {
        speech.translation = .closed
        return
      }
      guard hasText else { return }
      let regime = tracker.ensureSpeechRegime(for: id, segment: &speech, at: now)
      if speech.translation == .none {
        speech.translation = .firstRecorded
        if let onset = speech.onsetAt {
          tracker.recordDuration(from: onset, to: now, max: Self.maxOnsetLagNanoseconds, for: regime, into: \.onsetToFirstTranslation)
        }
        if let firstSourceAt = speech.source.firstSourceAt {
          tracker.recordDuration(
            from: firstSourceAt, to: now, max: Self.maxStageNanoseconds, for: regime,
            into: \.firstSourceToFirstTranslation)
        }
      }
      if status == .final {
        speech.translation = .closed
        if let sourceFinalAt = speech.source.sourceFinalAt {
          tracker.recordDuration(
            from: sourceFinalAt, to: now, max: Self.maxStageNanoseconds, for: regime,
            into: \.sourceFinalToFinalTranslation)
        }
      }
    }
  }

  /// Records speaker-label delay from source final for a tracked speech segment.
  mutating func recordSpeaker(segment id: UInt64, at now: UInt64) {
    guard case .speech(var speech) = segments[id], speech.speakerAt == nil else { return }
    speech.speakerAt = now
    if let regime = speech.regime, let sourceFinalAt = speech.source.sourceFinalAt {
      recordDuration(
        from: sourceFinalAt, to: now, max: Self.maxStageNanoseconds, for: regime,
        into: \.sourceFinalToSpeaker)
    }
    segments[id] = .speech(speech)
  }

  /// Records the first actual overlay presentation proxy for a tracked speech segment.
  mutating func recordOverlayPresented(segment id: UInt64, at now: UInt64) {
    guard case .speech(var speech) = segments[id], speech.overlayPresentedAt == nil else { return }
    speech.overlayPresentedAt = now
    if let regime = speech.regime {
      if let firstTextAt = speech.firstTextAt {
        recordDuration(
          from: firstTextAt, to: now, max: Self.maxOverlayNanoseconds, for: regime,
          into: \.eventToFirstOverlay)
      }
      if let onsetAt = speech.onsetAt {
        recordDuration(
          from: onsetAt, to: now, max: Self.maxOnsetLagNanoseconds, for: regime,
          into: \.onsetToFirstOverlay)
      }
    }
    segments[id] = .speech(speech)
  }

  /// Assigns a segment's speech regime once and claims a valid onset without leaking stale matches.
  private mutating func ensureSpeechRegime(
    for id: UInt64, segment: inout SpeechSegment, at now: UInt64
  ) -> SpeechRegime {
    if let existing = segment.regime { return existing }
    let onsetAt = lag.onset
    let matched = lag.recordText(segment: id, at: now) != nil
    let regime: SpeechRegime = matched ? (overall.segmentCount == 0 ? .cold : .postPause) : .ongoing
    segment.regime = regime
    segment.onsetAt = matched ? onsetAt : nil
    segment.firstTextAt = now
    overall.segmentCount += 1
    switch regime {
    case .cold: cold.segmentCount += 1
    case .postPause: postPause.segmentCount += 1
    case .ongoing: ongoing.segmentCount += 1
    }
    return regime
  }

  private mutating func updateSpeech(
    _ id: UInt64, _ body: (inout CaptionTimingTracker, inout SpeechSegment) -> Void
  ) -> Double? {
    guard id > evictedThrough || segments[id] != nil else { return nil }
    var speech: SpeechSegment
    switch segments[id] {
    case .cue:
      return nil
    case .speech(let existing):
      speech = existing
    case nil:
      speech = SpeechSegment()
    }
    let wasEmpty = speech.firstTextAt == nil
    body(&self, &speech)
    segments[id] = .speech(speech)
    trimSegments()
    guard wasEmpty, let first = speech.firstTextAt, let onset = speech.onsetAt else { return nil }
    return Double(first - onset) / 1_000_000
  }

  private mutating func trimSegments() {
    while segments.count > Self.trackedSegments, let oldest = segments.keys.min() {
      segments.removeValue(forKey: oldest)
      evictedThrough = max(evictedThrough, oldest)
    }
  }

  private mutating func recordDuration(
    from start: UInt64, to end: UInt64, max limit: UInt64, for regime: SpeechRegime,
    into keyPath: WritableKeyPath<RegimeWindows, TimingWindow>
  ) {
    guard end >= start else { return }
    let delta = end - start
    guard delta <= limit else { return }
    recordMilliseconds(Double(delta) / 1_000_000, for: regime, into: keyPath)
  }

  private mutating func recordMilliseconds(
    _ milliseconds: Double, for regime: SpeechRegime,
    into keyPath: WritableKeyPath<RegimeWindows, TimingWindow>
  ) {
    overall[keyPath: keyPath].record(milliseconds)
    switch regime {
    case .cold: cold[keyPath: keyPath].record(milliseconds)
    case .postPause: postPause[keyPath: keyPath].record(milliseconds)
    case .ongoing: ongoing[keyPath: keyPath].record(milliseconds)
    }
  }
}

/// What the capture worker lends to the UI once the engine exists. Both calls are safe from any
/// thread: `setPaused` never blocks, and `sentSeconds` stays valid after the engine stops.
struct EngineControl: Sendable {
  var setPaused: @Sendable (Bool) -> Void
  var sentSeconds: @Sendable () -> Double
  var sendDelaysMs: @Sendable () -> [UInt64] = { [] }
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
    case waiting, listening(EngineControl), paused(EngineControl), finished(Double, [UInt64])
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
  private var diagnostics = CaptionTimingTracker()
  private var control = ControlState.waiting
  private var pendingCues: [String] = []
  private var cueSegments: [UInt64] = []
  private let start = Date()
  private let clock: @Sendable () -> UInt64
  private let receive: @Sendable (String) -> Void
  private let receiveEvent: (@Sendable (CaptionEvent) -> Void)?

  init(
    receiveEvent: (@Sendable (CaptionEvent) -> Void)? = nil,
    clock: @escaping @Sendable () -> UInt64 = { AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) },
    receive: @escaping @Sendable (String) -> Void
  ) {
    self.clock = clock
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
      let now = clock()
      update(segment) { state in
        if state.sourceFinal { addProblem("Partial after source final for #\(segment)") }
        state.opened = true
      }
      let delay = diagnostics.recordSourcePartial(
        segment: segment, hasCommitted: !head.isEmpty, hasTentative: !tail.isEmpty, at: now)
      let note = lagNote(delay)
      description = "SourcePartial #\(segment)  \(head)\(tail.isEmpty ? "" : " ⟨\(tail)⟩")\(note)"
    case .sourceFinal(let segment, let text):
      let now = clock()
      update(segment) { state in
        if state.sourceFinal { addProblem("Duplicate source final for #\(segment)") }
        state.opened = true
        state.sourceFinal = true
      }
      sawSourceFinal = true
      let cue = !text.isEmpty && takeCue(segment, text)
      let note: String
      if cue {
        diagnostics.markCue(segment: segment)
        note = "  [sound cue]"
      } else {
        note = lagNote(diagnostics.recordSourceFinal(segment: segment, hasText: !text.isEmpty, at: now))
      }
      description = "SourceFinal #\(segment)  \(text)\(note)"
    case .translation(let segment, let head, let tail, let status, let revision):
      let now = clock()
      update(segment) { state in
        state.opened = true
        if state.translationFinal { addProblem("Translation after final for #\(segment)") }
        if revision != state.revision + 1 {
          addProblem("Translation revision out of order for #\(segment)")
        }
        state.revision = revision
        switch status {
        case .tentative:
          break
        case .final:
          if !state.sourceFinal { addProblem("Translation before source final for #\(segment)") }
          if !tail.isEmpty || head.isEmpty { addProblem("Invalid final translation for #\(segment)") }
          state.translationFinal = true
        case .unavailable:
          if !state.sourceFinal { addProblem("Translation before source final for #\(segment)") }
          if !head.isEmpty || !tail.isEmpty { addProblem("Invalid unavailable translation for #\(segment)") }
          state.translationFinal = true
        }
      }
      // With translation on, a cue arrives as a first and final translation.
      let cue = status == .final && revision == 1 && takeCue(segment, head)
      let hasText = !head.isEmpty || !tail.isEmpty
      let note: String
      if cue {
        diagnostics.markCue(segment: segment)
        note = "  [sound cue]"
      } else {
        note = lagNote(diagnostics.recordTranslation(segment: segment, hasText: hasText, status: status, at: now))
      }
      description =
        "Translation #\(segment) r\(revision) \(status)  \(head)\(tail.isEmpty ? "" : " ⟨\(tail)⟩")\(note)"
    case .speakerLayout(let segment, let parts):
      if parts.contains(where: { $0.speaker != nil || $0.overlapping }) {
        diagnostics.recordSpeaker(segment: segment, at: clock())
      }
      description = "SpeakerLayout #\(segment)  \(parts.count) parts"
    case .speaker(let segment, let speaker):
      diagnostics.recordSpeaker(segment: segment, at: clock())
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

  private func lagNote(_ milliseconds: Double?) -> String {
    guard let milliseconds else { return "" }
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

  /// Measures capture-to-worker delay and feeds audible onsets (-40 dBFS) to lag and diagnostics.
  /// This is an audible-onset proxy, not a speech detector.
  func recordCapturedAudio(_ samples: [Float], nanoseconds: UInt64, sampleRate: UInt32) {
    guard sampleRate > 0, !samples.isEmpty else { return }
    let receivedAt = clock()
    let firstAudible = samples.firstIndex(where: { abs($0) >= 0.01 })
    let lastAudible = firstAudible != nil ? samples.lastIndex(where: { abs($0) >= 0.01 }) : nil
    func time(_ index: Int) -> UInt64 {
      nanoseconds + UInt64(Double(index) / Double(sampleRate) * 1_000_000_000)
    }
    lock.lock()
    defer { lock.unlock() }
    // Audio heard while paused is not sent, so it must not start a lag or worker-delay sample.
    if case .paused = control { return }
    diagnostics.recordCaptureToWorker(capturedAt: nanoseconds, receivedAt: receivedAt)
    if let first = firstAudible, let last = lastAudible {
      let firstTime = time(first)
      let lastTime = time(last)
      diagnostics.recordAudible(first: firstTime, last: lastTime)
    }
  }

  /// Records the first post-commit display-link overlay presentation proxy for visible segments.
  func recordOverlayPresented(segments: [UInt64], at nanoseconds: UInt64) {
    guard !segments.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    for segment in segments {
      diagnostics.recordOverlayPresented(segment: segment, at: nanoseconds)
    }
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
    if value {
      diagnostics.clearOnset()
    }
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
    case .finished(let seconds, _): return seconds
    case .waiting: return 0
    }
  }

  /// Snapshot the provider outside the journal lock. Only live cloud sessions supply this data.
  var sendDelaysMs: [UInt64] {
    switch lock.withLock({ control }) {
    case .listening(let engine), .paused(let engine): return engine.sendDelaysMs()
    case .finished(_, let delays): return delays
    case .waiting: return []
    }
  }

  /// Releases the stopped consumer and its listener cycle after retaining the final measurements.
  func detach() {
    let sent = sentSeconds, delays = sendDelaysMs
    lock.withLock { control = .finished(sent, delays) }
  }

  /// Percentiles of the latest lag samples.
  var captionLag: CaptionLagSummary {
    lock.lock()
    defer { lock.unlock() }
    return diagnostics.lag.summary
  }

  /// Bounded metadata-only timing diagnostics. Reads provider send delays outside the lock.
  var timingDiagnostics: DiagnosticTimingSummary {
    let sendDelays = sendDelaysMs
    var summary = lock.withLock { diagnostics }.summary
    summary.captureToSend = TimingSummary.from(milliseconds: sendDelays.map { Double($0) })
    return summary
  }

  /// The first lag sample of this capture. The live and soak tests read it.
  var firstSourceDelayMilliseconds: Double? {
    lock.lock()
    defer { lock.unlock() }
    return diagnostics.lag.firstSampleMilliseconds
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
