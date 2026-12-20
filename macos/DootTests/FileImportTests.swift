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

  func testAppleFileImportPreservesFilePositionsAcrossGapsPauseAndDrainsSpeakersIntoHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("doot-apple-file-spk-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = EventJournal { _ in }
    let hosted = try HostedEngine(settings: HostedSettings(srcLang: "en", dstLang: nil,
      historyDir: directory.path, speakerLabels: true), listener: journal)
    let positions: [UInt64] = [12_000, 12_050, 12_100, 23_000, 23_050, 23_100]
    let reader = ImportReaderProbe(count: positions.count, positions: positions)
    let speech = ImportAppleSpeechProbe(finalPositions: [12_000: "first segment", 23_000: "second segment"])
    let route = AppleRouteConsumer(rate: 16_000, hosted: hosted, translator: nil,
      status: { journal.captureStatus($0) }, file: true,
      makeSpeech: { _, event, _ in speech.attach(event: event) })
    try await route.begin()

    let diarizer = BufferedTestDiarizer(speakers: 2, delayMs: 5) { sampleIndex in
      // First 150 ms (2400 samples) -> speaker 1; second 150 ms -> speaker 2.
      sampleIndex < 2_400 ? 1 : 2
    }
    let time = ImportClockProbe()
    speech.afterFeed = { position in
      if position == 12_100 {
        journal.expectCue("[music]")
        route.addCue("[music]", atMs: 15_000)
        journal.setPaused(true)
      }
    }
    time.afterSleep = { now in
      if journal.isPaused && now >= 0.05 { journal.setPaused(false) }
    }

    try await Task.detached {
      try FileImportSession.consume(
        reader: reader, consumer: route, realtime: false, journal: journal,
        makeSpeakers: { report, error in
          SpeakerDetector(capacity: 2, load: { diarizer }, onReport: report, onError: error)
        },
        clock: time.clock)
    }.value

    XCTAssertEqual(diarizer.appendedSamples, positions.count * 800, "fast import must not lose audio")
    let sessions = try historyList(dir: directory.path, query: "")
    let saved = try historyLoad(dir: directory.path, id: XCTUnwrap(sessions.first?.id))
    XCTAssertEqual(saved.segments.map(\.text), ["first segment", "[music]", "second segment"])
    XCTAssertEqual(saved.segments.map(\.startMs), [12_000, 15_000, 23_000])
    XCTAssertEqual(saved.segments.map(\.speaker), [1, nil, 2])
    try journal.verify()
  }

  func testAppleFileImportSpeakerFailuresReleaseWaitingLinesWithoutDeadlockOrAbort() async throws {
    // Part 1: Synchronous failure inside makeSpeakers releases waiting lines and import completes.
    do {
      let logs = CaptureLogs(), journal = EventJournal { logs.add($0) }
      let reader = ImportReaderProbe(count: 2), consumer = ImportConsumerProbe()
      try FileImportSession.consume(
        reader: reader, consumer: consumer, realtime: false, journal: journal,
        makeSpeakers: { _, error in
          let probe = ImportSpeakerProbe()
          error(SessionError.failed("Speaker init failed."))
          return probe
        })
      XCTAssertEqual(consumer.chunks, 2)
      XCTAssertEqual(consumer.speakerStops, 1)
      XCTAssertEqual(consumer.stops, 1)
      XCTAssertEqual(logs.lines.filter { $0.contains("Speaker colours stopped") }.count, 1)
    }

    // Part 2: Async failure inside SpeakerDetector while feed is waiting unblocks and saves captions.
    do {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent("doot-apple-file-fail-\(UUID())")
      defer { try? FileManager.default.removeItem(at: directory) }
      let logs = CaptureLogs(), journal = EventJournal { logs.add($0) }
      let hosted = try HostedEngine(settings: HostedSettings(srcLang: "en", dstLang: nil,
        historyDir: directory.path, speakerLabels: true), listener: journal)
      let reader = ImportReaderProbe(count: 4, positions: [0, 50, 100, 150])
      let speech = ImportAppleSpeechProbe(finalPositions: [0: "line one", 150: "line two"])
      let route = AppleRouteConsumer(rate: 16_000, hosted: hosted, translator: nil,
        status: { journal.captureStatus($0) }, file: true,
        makeSpeech: { _, event, _ in speech.attach(event: event) })
      try await route.begin()

      try await Task.detached {
        try FileImportSession.consume(
          reader: reader, consumer: route, realtime: false, journal: journal,
          makeSpeakers: { report, error in
            SpeakerDetector(capacity: 1, load: {
              try await Task.sleep(for: .milliseconds(15))
              throw SessionError.failed("Model unreadable.")
            }, onReport: report, onError: error)
          })
      }.value

      let sessions = try historyList(dir: directory.path, query: "")
      let saved = try historyLoad(dir: directory.path, id: XCTUnwrap(sessions.first?.id))
      XCTAssertEqual(saved.segments.map(\.text), ["line one", "line two"])
      XCTAssertEqual(saved.segments.map(\.speaker), [nil, nil])
      XCTAssertEqual(logs.lines.filter { $0.contains("Speaker colours stopped") }.count, 1)
      try journal.verify()
    }
  }

  func testAppleFileImportCancelWhileSpeakerFeedWaitsStopsPromptlyWithoutDraining() throws {
    let reader = ImportReaderProbe(count: 3), consumer = ImportConsumerProbe()
    let journal = EventJournal { _ in }
    let speaker = ImportSpeakerProbe()
    speaker.blockFeed = true
    speaker.onFeedStart = { journal.cancel() }
    XCTAssertThrowsError(try FileImportSession.consume(
      reader: reader, consumer: consumer, realtime: false, journal: journal,
      makeSpeakers: { _, _ in speaker })) {
      guard case SessionError.cancelled = $0 else { return XCTFail("Unexpected error: \($0)") }
    }
    XCTAssertTrue(reader.cancelled)
    XCTAssertTrue(speaker.cancelled)
    XCTAssertFalse(speaker.finished)
    XCTAssertEqual(consumer.stops, 1)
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
  private var speakerStopCount = 0
  private var times: [Double] = []
  var afterPush: @Sendable (Int) -> Void = { _ in }
  var clock: @Sendable () -> Double = { 0 }
  var chunks: Int { lock.withLock { chunkCount } }
  var stops: Int { lock.withLock { stopCount } }
  var speakerStops: Int { lock.withLock { speakerStopCount } }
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
  func speakerDetectionStopped() { lock.withLock { speakerStopCount += 1 } }
  func stop() { lock.withLock { stopCount += 1 } }
}

private final class ImportAppleSpeechProbe: SpeechInput, @unchecked Sendable {
  private let lock = NSLock()
  private let finalPositions: [UInt64: String]
  private var emitEvent: (@Sendable (AppleSpeechEvent) -> Void)?
  var afterFeed: @Sendable (UInt64) -> Void = { _ in }

  init(finalPositions: [UInt64: String]) { self.finalPositions = finalPositions }

  func attach(event: @escaping @Sendable (AppleSpeechEvent) -> Void) -> Self {
    lock.withLock { emitEvent = event }
    return self
  }

  func push(_ samples: [Float]) {}
  func feed(_ samples: [Float], positionMs: UInt64) async throws {
    let event = lock.withLock { emitEvent }
    if let text = finalPositions[positionMs] {
      event?(.speechFinal(text, startMs: positionMs, endMs: positionMs + 150))
    }
    afterFeed(positionMs)
  }
  func finish() async throws {}
  func cancel() async {}
}

private final class ImportSpeakerProbe: SpeakerInput, @unchecked Sendable {
  private let lock = NSLock()
  private var didCancel = false
  private var didFinish = false
  var blockFeed = false
  var onFeedStart: @Sendable () -> Void = {}
  var cancelled: Bool { lock.withLock { didCancel } }
  var finished: Bool { lock.withLock { didFinish } }

  func push(_ samples: [Float], sampleRate: UInt32) {}
  func feed(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) async throws {
    onFeedStart()
    if blockFeed {
      while !Task.isCancelled { try await Task.sleep(for: .milliseconds(5)) }
      throw CancellationError()
    }
  }
  func finish() async { lock.withLock { didFinish = true } }
  func cancel() { lock.withLock { didCancel = true } }
}

final class BufferedTestDiarizer: SpeakerDiarizer, @unchecked Sendable {
  private let lock = NSLock()
  private let speakers: Int
  private let delayMs: UInt32
  private let speakerForSample: @Sendable (Int) -> UInt8
  private var total = 0
  private var emitted = 0
  var appendedSamples: Int { lock.withLock { total } }

  init(speakers: Int, delayMs: UInt32, speakerForSample: @escaping @Sendable (Int) -> UInt8) {
    self.speakers = speakers
    self.delayMs = delayMs
    self.speakerForSample = speakerForSample
  }

  func appendAudio(_ samples: [Float]) {
    if delayMs > 0 { usleep(delayMs * 1_000) }
    lock.withLock { total += samples.count }
  }

  func processBuffered() throws -> [SpeakerChunkOutput] { [] }

  func finish() throws -> [SpeakerChunkOutput] {
    let remaining = lock.withLock { total / 160 - emitted }
    guard remaining > 0 else { return [] }
    var probs = [Float](repeating: 0.1, count: remaining * speakers)
    let startFrame = lock.withLock { emitted }
    for frame in 0..<remaining {
      let sample = (startFrame + frame) * 160
      let speaker = Int(speakerForSample(sample)) - 1
      if (0..<speakers).contains(speaker) {
        probs[frame * speakers + speaker] = 0.9
      }
    }
    lock.withLock { emitted += remaining }
    return [SpeakerChunkOutput(probabilities: probs, speakers: speakers, frameCount: remaining)]
  }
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
