import DootCore
import Foundation

/// The file loop can use a small scripted reader in tests.
protocol ImportAudioReader: Sendable {
  func next() async throws -> MediaFileReader.Chunk?
  func cancel()
}

extension MediaFileReader: ImportAudioReader {}

/// File progress is metadata, not a second capture state.
struct ImportProgress: Equatable, Sendable {
  let name: String
  var position: Double = 0
  var duration: Double = 0

  var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 }
  var text: String { "\(name) · \(Int(fraction * 100))% · \(UsageFormat.duration(position)) / \(UsageFormat.duration(duration))" }
}

/// A before/after comparison prevents an old session or another writer from being exported.
enum ImportSessionMatch: Equatable, Sendable {
  case session(HistorySummary), noTranscript, noMatch, ambiguous

  static func find(before: Set<String>, after: [HistorySummary], startedAtMs: UInt64,
                   endedAtMs: UInt64, source: String, target: String?) -> Self {
    let new = after.filter { !before.contains($0.id) && $0.startedAtMs >= startedAtMs && $0.startedAtMs <= endedAtMs }
    guard new.count <= 1 else { return .ambiguous }
    guard let session = new.first, session.srcLang == source, session.dstLang == target,
      session.segmentCount > 0 else { return .noMatch }
    return .session(session)
  }
}

/// The blocking session worker owns the file and consumer. Each async read/feed has one waiter.
enum FileImportSession {
  struct Clock: Sendable {
    var now: @Sendable () -> Double
    var sleep: @Sendable (Double) throws -> Void
    static let continuous = Clock(
      now: { ProcessInfo.processInfo.systemUptime }, sleep: { Thread.sleep(forTimeInterval: $0) })
  }

  /// Captures the directory before the engine exists and resolves the finished session after stop.
  static func run(
    url: URL, settings: EngineSettings, route: SpeechRoute, journal: EventJournal, soundCues: Bool,
    speakerModel: URL? = nil,
    confirm: @escaping @Sendable (Double) async -> Bool,
    onReady: @Sendable () throws -> Void,
    progress: @escaping @Sendable (ImportProgress) -> Void,
    finishing: @Sendable () -> Void
  ) throws -> ImportSessionMatch {
    guard let directory = settings.historyDir else {
      throw SessionError.settings("Turn on Save new caption sessions in History before importing a file.")
    }
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let reader = try wait(journal) { try await MediaFileReader(url: url) }
    defer { reader.cancel() }
    progress(ImportProgress(name: url.lastPathComponent, duration: reader.duration))
    if route.isCloud {
      let accepted = try wait(journal, timeout: .infinity) { await confirm(reader.duration) }
      guard accepted else { throw SessionError.cancelled }
    }
    try journal.checkCancellation()
    let before = Set(try historyList(dir: directory, query: "").map(\.id))
    let started = milliseconds()
    let consumer: any CaptureConsumer
    let makeAppleSpeakers: CaptureDelivery.SpeakerFactory?
    if route == .apple {
      guard #available(macOS 26, *) else { throw SessionError.settings("Apple captions need macOS 26 or later.") }
      let hosted = HostedSettings(srcLang: settings.srcLang, dstLang: settings.dstLang,
        historyDir: directory, speakerLabels: speakerModel != nil)
      consumer = try AppleRoute.prepare(hosted, journal: journal, file: true,
        progress: { journal.captureStatus($0) })(16_000)
      makeAppleSpeakers = CaptureDelivery.speakerDetector(model: speakerModel, capacity: 16)
    } else {
      consumer = CaptureDelivery(consumer: try GeminiConsumer(settings: settings, journal: journal),
        journal: journal, makeCue: soundCues ? CaptureDelivery.soundDetector : nil,
        makeSpeakers: CaptureDelivery.speakerDetector(model: speakerModel))
      makeAppleSpeakers = nil
    }
    var cues: SoundCueDetector?
    if soundCues, let apple = consumer as? AppleRouteConsumer {
      do {
        cues = try SoundCueDetector(sampleRate: 16_000, onCue: { _ in }, onTimedCue: { text, position in
          guard !journal.isCancelled else { return }
          journal.expectCue(text)
          apple.addCue(text, atMs: position)
        }, onError: { journal.captureStatus("Sound cues stopped. Captions continue. \($0.localizedDescription)") })
      } catch { journal.captureStatus("Sound cues stopped. Captions continue. \(error.localizedDescription)") }
    }
    try consume(reader: reader, consumer: consumer, realtime: route.isCloud, journal: journal,
      cues: cues, makeSpeakers: makeAppleSpeakers,
      onReady: onReady, progress: { position in
        progress(ImportProgress(name: url.lastPathComponent, position: position, duration: reader.duration))
      }, finishing: finishing)
    try check(journal)
    guard journal.hasFinishedCaption else { return .noTranscript }
    return ImportSessionMatch.find(before: before, after: try historyList(dir: directory, query: ""),
      startedAtMs: started, endedAtMs: milliseconds(), source: settings.srcLang, target: settings.dstLang)
  }

  /// Pause waits before the next read and retains a chunk if pause races its delivery.
  /// Pacing starts again after each chunk, so a pause or slow read never causes a catch-up burst.
  static func consume(
    reader: any ImportAudioReader, consumer: any CaptureConsumer, realtime: Bool, journal: EventJournal,
    cues: SoundCueDetector? = nil, makeSpeakers: CaptureDelivery.SpeakerFactory? = nil,
    speakerFinishTimeout: TimeInterval = 5,
    clock: Clock = .continuous, onReady: @Sendable () throws -> Void = {},
    progress: @Sendable (Double) -> Void = { _ in }, finishing: @Sendable () -> Void = {}
  ) throws {
    let speakers = makeSpeakers.map { SpeakerDelivery(consumer: consumer, journal: journal, make: $0) }
    var reachedEOF = false
    defer {
      reader.cancel()
      if let cues {
        if journal.isCancelled { cues.cancel() }
        else {
          do {
            if try LiveSession.blockingWait(1, { await cues.finish() }) == nil {
              cues.cancel()
              journal.captureStatus("Sound cues did not finish in time. Captions are saved.")
            }
          } catch { journal.captureStatus("Sound cue cleanup failed. \(error.localizedDescription)") }
        }
      }
      speakers?.finish(drain: reachedEOF && !journal.isCancelled, timeout: speakerFinishTimeout, cancel: journal)
      consumer.stop()
      journal.detach()
    }
    journal.attach(EngineControl(setPaused: { consumer.setPaused($0) }, sentSeconds: { consumer.sentSeconds() }))
    let deadline = clock.now() + 15
    while try !consumer.ready() {
      try check(journal)
      guard clock.now() < deadline else {
        throw SessionError.failed("The caption service did not connect within 15 seconds. Check the key and network.")
      }
      try clock.sleep(0.01)
    }
    try onReady()
    var previousEnd = 0.0
    while true {
      try waitUntilResumed(journal, clock: clock)
      guard let chunk = try wait(journal, { try await reader.next() }) else { break }
      try waitUntilResumed(journal, clock: clock)
      let start = Double(chunk.positionMs) / 1_000
      if realtime, start > previousEnd { try pace(start - previousEnd, journal: journal, clock: clock) }
      if let apple = consumer as? AppleRouteConsumer {
        try wait(journal) { try await apple.feed(chunk) }
      } else if let delivery = consumer as? CaptureDelivery {
        while try !delivery.pushFile(chunk.samples, sampleRate: 16_000) {
          try waitUntilResumed(journal, clock: clock)
        }
      } else {
        try consumer.push(chunk.samples, sampleRate: 16_000)
      }
      if let cues { try wait(journal) { try await cues.feed(chunk.samples, positionMs: chunk.positionMs) } }
      if let speakers {
        try wait(journal) { try await speakers.feed(chunk.samples, sampleRate: 16_000, positionMs: chunk.positionMs) }
      }
      let position = Double(chunk.positionMs) / 1_000 + Double(chunk.samples.count) / 16_000
      previousEnd = position
      progress(position)
      if realtime {
        try pace(Double(chunk.samples.count) / 16_000, journal: journal, clock: clock)
      }
    }
    try check(journal)
    reachedEOF = true
    finishing()
  }

  private static func pace(_ seconds: Double, journal: EventJournal, clock: Clock) throws {
    let end = clock.now() + seconds
    while clock.now() < end {
      try waitUntilResumed(journal, clock: clock)
      try clock.sleep(min(0.01, max(0, end - clock.now())))
    }
  }

  private static func waitUntilResumed(_ journal: EventJournal, clock: Clock) throws {
    try check(journal)
    while journal.isPaused {
      try clock.sleep(0.01)
      try check(journal)
    }
  }

  private static func check(_ journal: EventJournal) throws {
    try journal.checkCancellation()
    if let failure = journal.engineFailure { throw SessionError.failed(failure) }
  }

  private static func wait<T: Sendable>(
    _ journal: EventJournal, timeout: TimeInterval = 15, _ work: @escaping @Sendable () async throws -> T
  ) throws -> T {
    guard let result = try LiveSession.blockingWait(timeout, cancel: journal, work) else {
      throw SessionError.failed("The file import did not answer within 15 seconds. Cancel and try again.")
    }
    return result
  }

  private static func milliseconds() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000) }
}
