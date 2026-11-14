import DootCore
import XCTest

@testable import Doot

final class FileImportTests: XCTestCase {
  func testPacingWaitsWhilePausedWithoutReadingOrDroppingTheNextChunk() throws {
    let reader = ImportReaderProbe(count: 3), consumer = ImportConsumerProbe(), time = ImportClockProbe()
    let journal = EventJournal { _ in }
    let delivery = CaptureDelivery(consumer: consumer, journal: journal)
    consumer.afterPush = { count in
      if count == 1 { journal.setPaused(true) }
    }
    time.afterSleep = { now in
      if journal.isPaused {
        XCTAssertEqual(reader.reads, 1, "Pause must not ask the reader for another chunk.")
        XCTAssertEqual(consumer.chunks, 1)
        if now >= 0.1 { journal.setPaused(false) }
      }
    }
    try FileImportSession.consume(reader: reader, consumer: delivery, realtime: true,
      journal: journal, clock: time.clock)
    XCTAssertEqual(consumer.chunks, 3)
    XCTAssertEqual(consumer.sentSeconds(), 0.15, accuracy: 0.0001)
    XCTAssertGreaterThanOrEqual(time.now, 0.2)
    XCTAssertEqual(consumer.stops, 1)
    XCTAssertTrue(reader.cancelled)
    XCTAssertEqual(journal.sentSeconds, 0.15, accuracy: 0.0001)
    XCTAssertEqual(consumer.pushTimes.count, 3)
  }

  func testPlaybackPacingNeverSendsTwoChunksWithinTheirAudioDuration() throws {
    let reader = ImportReaderProbe(count: 4), consumer = ImportConsumerProbe(), time = ImportClockProbe()
    consumer.clock = { time.now }
    try FileImportSession.consume(reader: reader, consumer: consumer, realtime: true,
      journal: EventJournal { _ in }, clock: time.clock)
    for (actual, expected) in zip(consumer.pushTimes, [0, 0.05, 0.1, 0.15]) {
      XCTAssertEqual(actual, expected, accuracy: 0.0001)
    }
    XCTAssertEqual(time.now, 0.2, accuracy: 0.0001)
  }

  func testCancelWhilePausedReleasesTheFileAndStopsTheConsumer() throws {
    let reader = ImportReaderProbe(count: 4), consumer = ImportConsumerProbe(), time = ImportClockProbe()
    let journal = EventJournal { _ in }
    consumer.afterPush = { _ in journal.setPaused(true) }
    time.afterSleep = { _ in journal.cancel() }
    XCTAssertThrowsError(try FileImportSession.consume(reader: reader, consumer: consumer,
      realtime: true, journal: journal, clock: time.clock)) {
      guard case SessionError.cancelled = $0 else { return XCTFail("Unexpected error: \($0)") }
    }
    XCTAssertEqual(reader.reads, 1)
    XCTAssertEqual(consumer.chunks, 1)
    XCTAssertTrue(reader.cancelled)
    XCTAssertEqual(consumer.stops, 1)
  }

  func testGeminiPacesGapsInTheFileTimeline() throws {
    let reader = ImportReaderProbe(count: 3, positions: [0, 50, 2_050])
    let consumer = ImportConsumerProbe(), time = ImportClockProbe()
    consumer.clock = { time.now }
    try FileImportSession.consume(reader: reader, consumer: consumer, realtime: true,
      journal: EventJournal { _ in }, clock: time.clock)
    XCTAssertEqual(try XCTUnwrap(consumer.pushTimes.last), 2.05, accuracy: 0.0001)
    XCTAssertEqual(time.now, 2.1, accuracy: 0.0001)
    XCTAssertEqual(consumer.sentSeconds(), 0.15, accuracy: 0.0001)
  }

  func testEngineFailureStopsBeforeReadingMoreAndKeepsItsMessage() throws {
    let reader = ImportReaderProbe(count: 3), consumer = ImportConsumerProbe(), time = ImportClockProbe()
    let journal = EventJournal { _ in }
    consumer.afterPush = { _ in journal.onEvent(event: .error(message: "Captions stopped: the key was rejected. Fix the setting and start again.")) }
    XCTAssertThrowsError(try FileImportSession.consume(reader: reader, consumer: consumer,
      realtime: true, journal: journal, clock: time.clock)) {
      XCTAssertEqual($0.localizedDescription, "Captions stopped: the key was rejected. Fix the setting and start again.")
    }
    XCTAssertEqual(reader.reads, 1)
    XCTAssertTrue(reader.cancelled)
    XCTAssertEqual(consumer.stops, 1)
  }

  func testReaderDecodeErrorIsReportedAndConsumerIsReleased() throws {
    let reader = ImportReaderProbe(count: 3), consumer = ImportConsumerProbe()
    reader.failure = .decoding("Damaged audio.")
    XCTAssertThrowsError(try FileImportSession.consume(reader: reader, consumer: consumer,
      realtime: false, journal: EventJournal { _ in })) {
      XCTAssertEqual($0.localizedDescription, "Could not decode the audio. Damaged audio.")
    }
    XCTAssertTrue(reader.cancelled)
    XCTAssertEqual(consumer.stops, 1)
  }

  func testRealWAVThroughFakeGeminiConsumerKeepsAllFramesAndCountsUsage() async throws {
    let reader = try await MediaFileReader(url: AppleTestMedia.englishURL)
    let duration = reader.duration
    let engine = ImportConsumerProbe(), time = ImportClockProbe(), journal = EventJournal { _ in }
    try await Task.detached {
      let consumer = CaptureDelivery(consumer: engine, journal: journal)
      try FileImportSession.consume(reader: reader, consumer: consumer, realtime: true,
        journal: journal, clock: time.clock)
    }.value
    XCTAssertEqual(engine.sentSeconds(), duration, accuracy: 0.001)
    XCTAssertEqual(journal.sentSeconds, duration, accuracy: 0.001)
    XCTAssertGreaterThan(engine.chunks, 1)
    XCTAssertEqual(engine.stops, 1)
    XCTAssertEqual(time.now, duration, accuracy: 0.001)
  }

  func testFinishedSessionLookupRejectsOldWrongLanguageAndAmbiguousSessions() {
    func row(_ id: String, time: UInt64 = 100, source: String = "en", count: UInt32 = 1) -> HistorySummary {
      HistorySummary(id: id, title: "", srcLang: source, dstLang: nil, startedAtMs: time,
        segmentCount: count, preview: "hello")
    }
    func match(_ after: [HistorySummary]) -> ImportSessionMatch {
      ImportSessionMatch.find(before: ["old"], after: after, startedAtMs: 100, endedAtMs: 200,
        source: "en", target: nil)
    }
    XCTAssertEqual(match([row("old"), row("new")]), .session(row("new")))
    XCTAssertEqual(match([row("old")]), .noMatch)
    XCTAssertEqual(match([row("earlier", time: 99)]), .noMatch)
    XCTAssertEqual(match([row("later", time: 201)]), .noMatch)
    XCTAssertEqual(match([row("wrong", source: "es")]), .noMatch)
    XCTAssertEqual(match([row("empty", count: 0)]), .noMatch)
    XCTAssertEqual(match([row("a"), row("b")]), .ambiguous)
    XCTAssertEqual(match([row("a"), row("other-writer", source: "es")]), .ambiguous)
  }

  func testMediaErrorsHaveConcreteMessages() {
    XCTAssertEqual(MediaFileError.localFilesOnly.localizedDescription, "Choose a local audio or video file.")
    XCTAssertTrue(MediaFileError.unreadable.localizedDescription.contains("unreadable"))
    XCTAssertTrue(MediaFileError.noAudioTrack.localizedDescription.contains("no audio track"))
    XCTAssertTrue(MediaFileError.protectedMedia.localizedDescription.contains("DRM-protected"))
  }

  func testGeminiConfirmationIncludesRealDurationAndDecliningStartsNoEngine() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("doot-confirm-\(UUID())")
    let journal = EventJournal { _ in }
    let settings = EngineSettings(srcLang: "en", dstLang: nil, apiKey: "unused-fake-key", service: .gemini, historyDir: directory.path,
      contextHint: "", model: nil, silenceGate: false)
    do {
      _ = try await Task.detached {
        try FileImportSession.run(url: AppleTestMedia.englishURL, settings: settings, route: .gemini,
          journal: journal, soundCues: false, confirm: { duration in
            XCTAssertGreaterThan(duration, 0)
            return false
          }, onReady: { XCTFail("Declining must not start an engine.") }, progress: { _ in }, finishing: {})
      }.value
      XCTFail("Declining must cancel the import.")
    } catch { guard case SessionError.cancelled = error else { return XCTFail("Unexpected error: \(error)") } }
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    XCTAssertEqual(journal.sentSeconds, 0)
  }
}

/// No audio framework runs in these lifecycle, pacing, and error tests.
private final class ImportReaderProbe: ImportAudioReader, @unchecked Sendable {
  private let lock = NSLock()
  private let count: Int
  private let positions: [UInt64]?
  private var storedReads = 0
  private var didCancel = false
  var failure: MediaFileError?
  init(count: Int, positions: [UInt64]? = nil) { self.count = count; self.positions = positions }
  var reads: Int { lock.withLock { storedReads } }
  var cancelled: Bool { lock.withLock { didCancel } }
  func next() async throws -> MediaFileReader.Chunk? {
    try lock.withLock {
      if let failure { throw failure }
      guard storedReads < count else { return nil }
      defer { storedReads += 1 }
      return MediaFileReader.Chunk(samples: Array(repeating: 0.25, count: 800),
        positionMs: positions?[storedReads] ?? UInt64(storedReads * 50))
    }
  }
  func cancel() { lock.withLock { didCancel = true } }
}

private final class ImportConsumerProbe: CaptureConsumer, @unchecked Sendable {
  private let lock = NSLock()
  private var frames = 0
  private var chunkCount = 0
  private var stopCount = 0
  private var times: [Double] = []
  var afterPush: @Sendable (Int) -> Void = { _ in }
  var clock: @Sendable () -> Double = { 0 }
  var chunks: Int { lock.withLock { chunkCount } }
  var stops: Int { lock.withLock { stopCount } }
  var pushTimes: [Double] { lock.withLock { times } }
  func ready() throws -> Bool { true }
  func push(_ samples: [Float], sampleRate: UInt32) throws {
    let count = lock.withLock {
      frames += samples.count
      chunkCount += 1
      times.append(clock())
      return chunkCount
    }
    afterPush(count)
  }
  func setPaused(_ paused: Bool) {}
  func sentSeconds() -> Double { lock.withLock { Double(frames) / 16_000 } }
  func addCue(_ text: String) {}
  func stop() { lock.withLock { stopCount += 1 } }
}

private final class ImportClockProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var time = 0.0
  var afterSleep: @Sendable (Double) -> Void = { _ in }
  var now: Double { lock.withLock { time } }
  var clock: FileImportSession.Clock {
    FileImportSession.Clock(now: { self.now }, sleep: { seconds in
      self.lock.withLock { self.time += seconds }
      self.afterSleep(self.now)
    })
  }
}
