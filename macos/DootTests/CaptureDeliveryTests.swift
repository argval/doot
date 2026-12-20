import AudioToolbox
import AVFoundation
import DootCore
import XCTest

@testable import Doot

final class CaptureDeliveryTests: XCTestCase {
  func testLiveCapturePreservesAudioAgeAndLastSendMeasurements() throws {
    let journal = EventJournal { _ in }, engine = EngineProbe()
    let delivery = CaptureDelivery(consumer: GeminiConsumer(engine: engine, journal: journal), journal: journal)
    journal.attach(EngineControl(setPaused: { _ in }, sentSeconds: { 0 }, sendDelaysMs: { delivery.sendDelaysMs() }))
    try delivery.pushCaptured([0.25], sampleRate: 48_000, ageNs: 59_000_000)
    XCTAssertEqual(engine.ages, [59_000_000])
    delivery.stop()
    journal.detach()
    XCTAssertEqual(journal.sendDelaysMs, [59])
  }

  func testStopDrainsFinalFileCuesBeforeClosingTheEngineAndIsIdempotent() throws {
    let journal = EventJournal { _ in }, engine = EngineProbe(), cues = CueHarness()
    let consumer = GeminiConsumer(engine: engine, journal: journal)
    let delivery = CaptureDelivery(consumer: consumer, journal: journal,
      makeCue: { rate, cue, error in cues.make(rate, cue, error) })
    XCTAssertTrue(try delivery.pushFile([0.1], sampleRate: 16_000))
    let input = cues.inputs[0]
    input.afterFinish = { [cue = input.cue] in cue("[music]") }
    delivery.stop()
    delivery.stop()
    input.cue("[late]")
    XCTAssertEqual(engine.cues, ["[music]"])
    XCTAssertEqual(engine.stops, 1)
    XCTAssertTrue(input.finished)
  }
  func testFinishedJournalReleasesTheConsumerAndKeepsFinalUsage() {
    let journal = EventJournal { _ in }
    var consumer: ConsumerProbe? = ConsumerProbe()
    consumer?.sent = 12
    weak let released = consumer
    journal.attach(EngineControl(setPaused: { [consumer] in consumer?.setPaused($0) },
      sentSeconds: { [consumer] in consumer?.sentSeconds() ?? 0 }))
    journal.setPaused(true)
    journal.detach()
    consumer = nil
    XCTAssertNil(released)
    XCTAssertEqual(journal.sentSeconds, 12)
    journal.setPaused(false)
    XCTAssertFalse(journal.isPaused)
  }
  func testSharedLoopFeedsTheChosenConsumerAndReleasesCaptureBeforeStop() throws {
    for chosen in 0...1 {
      let journal = EventJournal { _ in }, tap = TapProbe()
      let consumers = [ConsumerProbe(), ConsumerProbe()]
      consumers[chosen].afterPush = { journal.cancel() }
      consumers[chosen].afterStop = { XCTAssertFalse(tap.isRunning) }
      XCTAssertThrowsError(try LiveSession.run(journal: journal, capture: tap,
        onReady: { tap.feed = true }, progress: { _ in }, makeConsumer: { rate in
          XCTAssertEqual(rate, 16_000)
          return consumers[chosen]
        })) { error in
          if case SessionError.cancelled = error {} else { XCTFail("Unexpected error: \(error)") }
        }
      XCTAssertEqual(consumers[chosen].chunks, [Array(repeating: 0.25, count: 800)])
      XCTAssertTrue(consumers[1 - chosen].chunks.isEmpty)
      XCTAssertEqual(consumers[chosen].stops, 1)
    }
  }

  func testAppWhoseAudioIsGoneAtRestartEndsTheSessionWithoutWaiting() throws {
    let journal = EventJournal { _ in }, tap = GoneAppProbe(), lines = CaptureLogs()
    let started = Date()
    XCTAssertThrowsError(try LiveSession.run(journal: journal, capture: tap,
      source: .app(bundleID: "com.google.Chrome", name: "Chrome"), progress: { lines.add($0) },
      makeConsumer: { _ in ConsumerProbe() })) { error in
        XCTAssertEqual(error.localizedDescription, "No audio from Chrome yet. Play something in Chrome, then start again.")
      }
    XCTAssertEqual(tap.starts, 2, "The process change restarts the tap once, then the session ends.")
    XCTAssertLessThan(Date().timeIntervalSince(started), 5, "No 30 s device wait for a missing app.")
    XCTAssertEqual(lines.lines.prefix(2), ["Requesting system audio access…",
      "Listening to Chrome. Play a video or other speech in Chrome."])
  }

  func testSpeakerModelLivesForTheSessionAndItsTurnsReachTheEngineUntilStop() throws {
    let journal = EventJournal { _ in }, engine = EngineProbe(), speakers = SpeakerHarness()
    let delivery = CaptureDelivery(consumer: GeminiConsumer(engine: engine, journal: journal), journal: journal,
      makeSpeakers: { report, error in speakers.make(report, error) })
    let input = speakers.inputs[0]
    try delivery.push([0.1], sampleRate: 48_000)
    input.report(.turn(speaker: 2, startAgoMs: 900, endAgoMs: 200))
    delivery.setPaused(true)
    try delivery.push([0.2], sampleRate: 48_000)
    input.report(.turn(speaker: 1, startAgoMs: 1_500, endAgoMs: 1_000))
    delivery.setPaused(false)
    try delivery.push([0.3], sampleRate: 16_000)
    XCTAssertEqual(speakers.inputs.count, 1, "a pause or a new rate keeps the model and its speaker numbers")
    XCTAssertEqual(input.chunks.map(\.0), [[0.1], [0.3]], "paused audio goes nowhere")
    XCTAssertEqual(input.chunks.map(\.1), [48_000, 16_000])
    input.afterFinish = { [report = input.report] in report(.covered(agoMs: 0)) }
    input.afterStop = { XCTAssertEqual(engine.stops, 0, "the last turns come before the engine stops") }
    delivery.stop()
    input.report(.turn(speaker: 4, startAgoMs: 100, endAgoMs: 0))
    XCTAssertEqual(engine.speakers, [
      .turn(speaker: 2, startAgoMs: 900, endAgoMs: 200), .turn(speaker: 1, startAgoMs: 1_500, endAgoMs: 1_000),
      .covered(agoMs: 0),
    ], "turns pass a pause, the last progress comes before the engine stops, and nothing passes a stop")
    XCTAssertEqual(engine.stops, 1)
  }

  func testStopAfterJournalCancelDrainsFinalSpeakerLabelsThenRejectsLateReports() throws {
    let journal = EventJournal { _ in }, engine = EngineProbe(), speakers = SpeakerHarness()
    let delivery = CaptureDelivery(consumer: GeminiConsumer(engine: engine, journal: journal), journal: journal,
      makeSpeakers: { report, error in speakers.make(report, error) })
    let input = speakers.inputs[0]
    try delivery.push([0.1], sampleRate: 16_000)
    journal.cancel()
    input.report(.turn(speaker: 1, startAgoMs: 800, endAgoMs: 400))
    input.afterFinish = { [report = input.report] in
      report(.turn(speaker: 2, startAgoMs: 300, endAgoMs: 0))
      report(.covered(agoMs: 0))
    }
    input.afterStop = { XCTAssertEqual(engine.stops, 0, "final speaker labels must arrive before the engine stops") }
    delivery.stop()
    input.report(.turn(speaker: 3, startAgoMs: 50, endAgoMs: 0))
    input.report(.covered(agoMs: 0))
    XCTAssertEqual(engine.speakers, [
      .turn(speaker: 1, startAgoMs: 800, endAgoMs: 400),
      .turn(speaker: 2, startAgoMs: 300, endAgoMs: 0),
      .covered(agoMs: 0),
    ], "speaker labels drain after journal cancel through finishing, and late reports after stop are rejected")
    XCTAssertEqual(engine.stops, 1)
  }

  func testAFailedSpeakerModelIsReportedOnceAndCaptionsContinue() throws {
    let logs = CaptureLogs(), journal = EventJournal { logs.add($0) }, engine = EngineProbe()
    let speakers = SpeakerHarness()
    let delivery = CaptureDelivery(consumer: GeminiConsumer(engine: engine, journal: journal), journal: journal,
      makeSpeakers: { report, error in speakers.make(report, error) })
    let input = speakers.inputs[0]
    try delivery.push([0.1], sampleRate: 16_000)
    input.error(SpeakerError.audioFormat)
    input.error(SpeakerError.audioFormat)
    input.report(.covered(agoMs: 0))
    XCTAssertTrue(engine.speakers.isEmpty)
    try delivery.push([0.2], sampleRate: 16_000)
    XCTAssertEqual(engine.chunks, [[0.1], [0.2]])
    XCTAssertEqual(input.chunks.count, 1)
    XCTAssertTrue(input.cancelled)
    XCTAssertEqual(logs.lines.filter { $0.contains("Speaker colours stopped") }.count, 1)
    delivery.stop()
  }

  func testSpeakerTurnsAreTheSpansAboveOneHalfForEachSpeaker() {
    // Two speakers, four frames: speaker 1 talks in frames 0-1, speaker 2 in frames 1-3.
    let probabilities: [Float] = [0.9, 0.1, 0.8, 0.7, 0.5, 0.9, 0.2, 0.6]
    XCTAssertEqual(SpeakerTurn.turns(probabilities: probabilities, speakers: 2, firstFrame: 100), [
      SpeakerTurn(speaker: 1, startFrame: 100, endFrame: 102),
      SpeakerTurn(speaker: 2, startFrame: 101, endFrame: 104),
    ])
    XCTAssertTrue(SpeakerTurn.turns(probabilities: [0.1, 0.2], speakers: 2, firstFrame: 0).isEmpty)
  }

  func testCueUsesGeminiAddCueAndNoAudioOrLateCuesPassPause() throws {
    let journal = EventJournal { _ in }, engine = EngineProbe(), cues = CueHarness()
    let consumer = GeminiConsumer(engine: engine, journal: journal)
    let delivery = CaptureDelivery(consumer: consumer, journal: journal, makeCue: { rate, cue, error in cues.make(rate, cue, error) })
    try delivery.push([0.1], sampleRate: 16_000)
    cues.inputs[0].cue("[music]")
    XCTAssertEqual(engine.cues, ["[music]"])
    delivery.setPaused(true)
    try delivery.push([0.2], sampleRate: 16_000)
    cues.inputs[0].cue("[laughter]")
    XCTAssertEqual(engine.chunks, [[0.1]])
    XCTAssertEqual(cues.inputs[0].chunks, [[0.1]])
    delivery.setPaused(false)
    try delivery.push([0.3], sampleRate: 16_000)
    cues.inputs[0].cue("[old]")
    cues.inputs[0].error(SessionError.failed("Old classifier error."))
    cues.inputs[1].cue("[applause]")
    try delivery.push([0.4], sampleRate: 48_000)
    cues.inputs[1].cue("[wrong rate]")
    cues.inputs[2].cue("[laughter]")
    XCTAssertEqual(engine.cues, ["[music]", "[applause]", "[laughter]"])
    XCTAssertEqual(cues.rates, [16_000, 16_000, 48_000])
    delivery.stop()
    cues.inputs[2].cue("[late]")
    XCTAssertEqual(engine.cues.count, 3)
    XCTAssertEqual(engine.stops, 1)
    XCTAssertTrue(cues.inputs[0].cancelled)
    XCTAssertTrue(cues.inputs[1].cancelled)
    XCTAssertTrue(cues.inputs[2].finished)
  }

  func testFileDetectorIsReplacedOutsideTheDeliveryLock() throws {
    let journal = EventJournal { _ in }, engine = EngineProbe(), cues = CueHarness()
    let delivery = CaptureDelivery(consumer: GeminiConsumer(engine: engine, journal: journal), journal: journal,
      makeCue: { rate, cue, error in cues.make(rate, cue, error) })
    XCTAssertTrue(try delivery.pushFile([0.1], sampleRate: 16_000))
    let old = cues.inputs[0]
    // A classifier callback on another thread needs the delivery lock while `cancel` waits for it.
    old.onCancel = {
      let done = DispatchSemaphore(value: 0)
      DispatchQueue.global().async { old.cue("[music]"); done.signal() }
      XCTAssertEqual(done.wait(timeout: .now() + 2), .success, "cancel ran under the delivery lock")
    }
    delivery.setPaused(true)
    delivery.setPaused(false)
    XCTAssertTrue(try delivery.pushFile([0.2], sampleRate: 16_000))
    XCTAssertTrue(old.cancelled)
    XCTAssertEqual(engine.chunks, [[0.1], [0.2]])
  }

  func testCueErrorsReportOnceAndNeverStopOrRetryTheSpeechConsumer() throws {
    let logs = CaptureLogs(), journal = EventJournal { logs.add($0) }, speech = ConsumerProbe(), cues = CueHarness()
    let delivery = CaptureDelivery(consumer: speech, journal: journal, makeCue: { rate, cue, error in cues.make(rate, cue, error) })
    try delivery.push([1], sampleRate: 16_000)
    cues.inputs[0].error(SessionError.failed("Classifier unavailable."))
    cues.inputs[0].error(SessionError.failed("Repeated error."))
    try delivery.push([2], sampleRate: 48_000)
    delivery.stop()
    XCTAssertEqual(speech.chunks, [[1], [2]])
    XCTAssertEqual(cues.inputs.count, 1)
    XCTAssertEqual(logs.lines.filter { $0.contains("Sound cues stopped") }.count, 1)
  }

  func testAppleCueUsesCurrentAudioPositionWithoutFinishingSpeech() async throws {
    let journal = EventJournal { _ in }
    let host = CueHost(), speech = EmptySpeech()
    let consumer = AppleRouteConsumer(rate: 16_000, hosted: host, translator: nil, status: { _ in },
      makeSpeech: { _, _, _ in speech })
    try await consumer.begin()
    let delivery = CaptureDelivery(consumer: consumer, journal: journal)
    delivery.addCue("[music]")
    delivery.setPaused(true)
    delivery.addCue("[laughter]")
    delivery.stop()
    XCTAssertEqual(host.cues.map(\.0), ["[music]"])
    XCTAssertLessThanOrEqual(try XCTUnwrap(host.cues.first?.1), consumer.elapsedMs)
    XCTAssertEqual(host.finals, 0)
  }

  /// Optional local smoke check using the speaker experiment cache. Never downloads assets.
  func testCachedSpeakerModelReportsMultipleVoicesOnTheFileClock() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("experiments/speakers")
    let model = root.appendingPathComponent("vendor/models/nemotron3-s32")
    let audio = root.appendingPathComponent("clips/ami-ES2004a-4spk.wav")
    try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path) && FileManager.default.fileExists(atPath: audio.path),
      "The local AMI recording and Core ML model are optional.")
    let file = try AVAudioFile(forReading: audio)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_600))
    let reports = SpeakerReportBox(), errors = ErrorBox()
    let detector = SpeakerDetector(directory: model, capacity: 16,
      onReport: { reports.add($0) }, onError: { errors.add($0) })
    for index in 0..<350 {
      try file.read(into: buffer, frameCount: 1_600)
      let channel = try XCTUnwrap(buffer.floatChannelData?[0])
      let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
      try await detector.feed(samples, sampleRate: 16_000, positionMs: 12_000 + UInt64(index * 100))
    }
    await detector.finish()
    XCTAssertTrue(errors.errors.isEmpty, errors.errors.joined(separator: " "))
    let voices = reports.items.compactMap { report -> UInt8? in
      guard case .timedTurn(let speaker, let start, let end) = report else { return nil }
      XCTAssertGreaterThanOrEqual(start, 12_000)
      XCTAssertGreaterThan(end, start)
      return speaker
    }
    XCTAssertGreaterThanOrEqual(Set(voices).count, 2)
    guard case .timedCovered(let through) = reports.items.last else { return XCTFail("Missing final coverage") }
    XCTAssertEqual(Double(through), 47_000, accuracy: 80)
  }

  func testSpeakerTimelineAlignsOffsetsSplitsAcrossLongPauseAndFlushesPerSegment() {
    var timeline = SpeakerTimeline()
    // 100 ms starting at 250 ms, then a contiguous 50 ms chunk with tiny jitter (stays one segment).
    timeline.append(sampleCount: 1_600, atMs: 250)
    timeline.append(sampleCount: 800, atMs: 352)
    // A 120-second pause (> 60s core turn memory), then 100 ms starting at 120_400 ms.
    timeline.append(sampleCount: 1_600, atMs: 120_400)

    // Turn 1 spans across the pause boundary (frames 10..20 = 100..200 ms of diarizer audio).
    let reports = timeline.report(
      turns: [SpeakerTurn(speaker: 1, startFrame: 10, endFrame: 20)],
      throughFrame: 25)
    XCTAssertEqual(reports, [
      .timedTurn(speaker: 1, startMs: 350, endMs: 400),
      .timedCovered(throughMs: 400),
      .timedTurn(speaker: 1, startMs: 120_400, endMs: 120_450),
      .timedCovered(throughMs: 120_500),
    ], "pre-pause turns and coverage must flush before post-pause turns can evict them")

    // Subsequent chunk after pruning still aligns to the post-pause segment.
    timeline.append(sampleCount: 800, atMs: 120_500)
    let next = timeline.report(
      turns: [SpeakerTurn(speaker: 2, startFrame: 25, endFrame: 30)],
      throughFrame: 30)
    XCTAssertEqual(next, [
      .timedTurn(speaker: 2, startMs: 120_500, endMs: 120_550),
      .timedCovered(throughMs: 120_550),
    ])
  }

  func testSpeakerDetectorLosslessFeedUnderFastBurstAndAsyncFailureUnblocksFeed() async throws {
    // Part 1: Fast file feed exceeding small queue capacity loses zero samples and preserves file times.
    let reports = SpeakerReportBox()
    let errors = ErrorBox()
    let diarizer = BufferedTestDiarizer(speakers: 1, delayMs: 5) { _ in 1 }
    let detector = SpeakerDetector(capacity: 2, load: { diarizer },
      onReport: { reports.add($0) }, onError: { errors.add($0) })
    let positions: [UInt64] = [12_000, 12_050, 12_100, 12_150, 23_000, 23_050]
    for position in positions {
      try await detector.feed([Float](repeating: 0.25, count: 800), sampleRate: 16_000, positionMs: position)
    }
    await detector.finish()
    XCTAssertEqual(diarizer.appendedSamples, positions.count * 800, "file feed must never drop audio")
    XCTAssertTrue(errors.errors.isEmpty)
    XCTAssertTrue(reports.items.contains(.timedTurn(speaker: 1, startMs: 12_000, endMs: 12_200)))
    XCTAssertTrue(reports.items.contains(.timedTurn(speaker: 1, startMs: 23_000, endMs: 23_100)))
    XCTAssertEqual(reports.items.last, .timedCovered(throughMs: 23_100))

    // Part 2: Asynchronous diarizer failure fires onError once and unblocks feed without throwing.
    let failErrors = ErrorBox()
    let failing = SpeakerDetector(capacity: 1, load: {
      try await Task.sleep(for: .milliseconds(20))
      throw SessionError.failed("Corrupt speaker model.")
    }, onReport: { _ in }, onError: { failErrors.add($0) })
    for index in 0..<4 {
      try await failing.feed([Float](repeating: 0.1, count: 800), sampleRate: 16_000, positionMs: UInt64(index * 50))
    }
    await failing.finish()
    XCTAssertEqual(failErrors.errors.count, 1)
  }

  func testAppleLiveDeliveryForwardsTimedPositionsAndSkipsDroppedRestartAudio() async throws {
    let journal = EventJournal { _ in }, host = CueHost(), speech = EmptySpeech(), speakers = SpeakerHarness()
    let consumer = AppleRouteConsumer(rate: 16_000, hosted: host, translator: nil, status: { _ in },
      makeSpeech: { _, _, _ in speech })
    try await consumer.begin()
    let delivery = CaptureDelivery(consumer: consumer, journal: journal,
      makeSpeakers: { report, error in speakers.make(report, error) })
    let input = speakers.inputs[0]

    try delivery.push([Float](repeating: 0.1, count: 800), sampleRate: 16_000)
    try delivery.push([Float](repeating: 0.1, count: 800), sampleRate: 16_000)
    XCTAssertEqual(input.timedChunks.count, 2)
    XCTAssertEqual(input.timedChunks[1].2 - input.timedChunks[0].2, 50)

    // Sample-rate change drops audio until the new speech session opens; speaker detector skips it too.
    try delivery.push([Float](repeating: 0.1, count: 2_400), sampleRate: 48_000)
    XCTAssertEqual(input.timedChunks.count, 2, "chunks dropped during speech restart must not feed speakers")

    input.report(.timedTurn(speaker: 2, startMs: 100, endMs: 400))
    input.report(.timedCovered(throughMs: 400))
    XCTAssertEqual(host.speakers, [
      .timedTurn(speaker: 2, startMs: 100, endMs: 400),
      .timedCovered(throughMs: 400),
    ])
    delivery.stop()
    XCTAssertEqual(host.speakerStops, 0)
  }

  func testAppleLiveSynchronousPushErrorCallsSpeakerDetectionStopped() async throws {
    let journal = EventJournal { _ in }, host = CueHost(), speech = EmptySpeech(), speakers = SpeakerHarness()
    let consumer = AppleRouteConsumer(rate: 16_000, hosted: host, translator: nil, status: { _ in },
      makeSpeech: { _, _, _ in speech })
    try await consumer.begin()
    let delivery = CaptureDelivery(consumer: consumer, journal: journal,
      makeSpeakers: { report, error in speakers.make(report, error) })
    let input = speakers.inputs[0]
    input.onPush = { [error = input.error] in error(SpeakerError.audioFormat) }
    try delivery.push([Float](repeating: 0.1, count: 800), sampleRate: 16_000)
    XCTAssertEqual(host.speakerStops, 1)
    XCTAssertTrue(input.cancelled)
    delivery.stop()
  }
}

/// All tap operations run on the test's worker, including the ready callback.
private final class TapProbe: CaptureSource, @unchecked Sendable {
  let sampleRate: UInt32 = 16_000
  let droppedFrames: UInt64 = 0
  var callbackCount: UInt64 = 0
  var isRunning = false
  var feed = false
  func start() throws { isRunning = true }
  func stop() -> String? { isRunning = false; return nil }
  func routeChanged() throws -> Bool { false }
  func read(into samples: inout [Float]) throws -> (count: Int, nanoseconds: UInt64)? {
    guard feed else { return nil }
    feed = false
    callbackCount += 1
    samples.replaceSubrange(0..<800, with: repeatElement(0.25, count: 800))
    return (800, AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()))
  }
}

/// An app tap whose processes change once and are gone at the restart.
private final class GoneAppProbe: CaptureSource, @unchecked Sendable {
  let sampleRate: UInt32 = 16_000
  let droppedFrames: UInt64 = 0
  let callbackCount: UInt64 = 0
  var isRunning = false
  var starts = 0
  func start() throws {
    starts += 1
    if starts > 1 { throw AppAudio.NotPlaying(name: "Chrome") }
    isRunning = true
  }
  func stop() -> String? { isRunning = false; return nil }
  func routeChanged() throws -> Bool { true }
  func read(into samples: inout [Float]) throws -> (count: Int, nanoseconds: UInt64)? { nil }
}

private final class ConsumerProbe: CaptureConsumer, @unchecked Sendable {
  var chunks: [[Float]] = []
  var stops = 0
  var sent = 0.0
  var afterPush: @Sendable () -> Void = {}
  var afterStop: @Sendable () -> Void = {}
  func ready() throws -> Bool { true }
  func push(_ samples: [Float], sampleRate: UInt32) throws { chunks.append(samples); afterPush() }
  func setPaused(_ paused: Bool) {}
  func sentSeconds() -> Double { sent }
  func addCue(_ text: String) {}
  func stop() { stops += 1; afterStop() }
}

private final class EngineProbe: EngineProtocol, @unchecked Sendable {
  var chunks: [[Float]] = []
  var cues: [String] = []
  var speakers: [SpeakerReport] = []
  var stops = 0
  func pushAudio(samples: [Float], sampleRate: UInt32) throws { chunks.append(samples) }
  func pushCapturedAudio(samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws {
    ages.append(ageNs)
    try pushAudio(samples: samples, sampleRate: sampleRate)
  }
  var ages: [UInt64] = []
  func sendDelaysMs() -> [UInt64] { ages.map { $0 / 1_000_000 } }
  func setPaused(paused: Bool) {}
  func sentAudioSeconds() -> Double { 0 }
  func addCue(text: String) { cues.append(text) }
  func addSpeaker(speaker: UInt8, startAgoMs: UInt32, endAgoMs: UInt32) {
    speakers.append(.turn(speaker: speaker, startAgoMs: startAgoMs, endAgoMs: endAgoMs))
  }
  func speakersCovered(coveredAgoMs: UInt32) { speakers.append(.covered(agoMs: coveredAgoMs)) }
  func stop() { stops += 1 }
}

private final class CueHarness: @unchecked Sendable {
  var inputs: [CueProbe] = []
  var rates: [UInt32] = []
  func make(_ rate: UInt32, _ cue: @escaping @Sendable (String) -> Void,
    _ error: @escaping @Sendable (any Error) -> Void) -> CueProbe {
    let input = CueProbe(cue, error)
    rates.append(rate)
    inputs.append(input)
    return input
  }
}

private final class CueProbe: CueInput, @unchecked Sendable {
  let cue: @Sendable (String) -> Void
  let error: @Sendable (any Error) -> Void
  private let lock = NSLock()
  private var didFinish = false
  private var didCancel = false
  var chunks: [[Float]] = []
  var afterFinish: @Sendable () -> Void = {}
  var onCancel: @Sendable () -> Void = {}
  var finished: Bool { lock.withLock { didFinish } }
  var cancelled: Bool { lock.withLock { didCancel } }
  init(_ cue: @escaping @Sendable (String) -> Void, _ error: @escaping @Sendable (any Error) -> Void) {
    self.cue = cue; self.error = error
  }
  func push(_ samples: [Float]) { chunks.append(samples) }
  func cancel() { onCancel(); lock.withLock { didCancel = true } }
  func finish() async { afterFinish(); lock.withLock { didFinish = true } }
}

private final class SpeakerHarness: @unchecked Sendable {
  var inputs: [SpeakerProbe] = []
  func make(_ report: @escaping SpeakerDetector.OnReport, _ error: @escaping @Sendable (any Error) -> Void) -> SpeakerProbe {
    let input = SpeakerProbe(report, error)
    inputs.append(input)
    return input
  }
}

private final class SpeakerProbe: SpeakerInput, @unchecked Sendable {
  let report: SpeakerDetector.OnReport
  let error: @Sendable (any Error) -> Void
  private let lock = NSLock()
  private var didCancel = false
  var chunks: [([Float], UInt32)] = []
  var timedChunks: [([Float], UInt32, UInt64)] = []
  var fedChunks: [([Float], UInt32, UInt64)] = []
  var onPush: @Sendable () -> Void = {}
  var afterFinish: @Sendable () -> Void = {}
  var afterStop: @Sendable () -> Void = {}
  var cancelled: Bool { lock.withLock { didCancel } }
  init(_ report: @escaping SpeakerDetector.OnReport, _ error: @escaping @Sendable (any Error) -> Void) {
    self.report = report; self.error = error
  }
  func push(_ samples: [Float], sampleRate: UInt32) {
    lock.withLock { chunks.append((samples, sampleRate)) }
    onPush()
  }
  func push(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) {
    lock.withLock { timedChunks.append((samples, sampleRate, positionMs)) }
    onPush()
  }
  func feed(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) async throws {
    lock.withLock { fedChunks.append((samples, sampleRate, positionMs)) }
  }
  func cancel() { lock.withLock { didCancel = true } }
  func finish() async { afterFinish(); afterStop() }
}

private final class SpeakerReportBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [SpeakerReport] = []
  var items: [SpeakerReport] { lock.withLock { stored } }
  func add(_ item: SpeakerReport) { lock.withLock { stored.append(item) } }
}

private final class ErrorBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var errors: [String] { lock.withLock { stored } }
  func add(_ error: any Error) { lock.withLock { stored.append(error.localizedDescription) } }
}

final class CaptureLogs: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var lines: [String] { lock.withLock { stored } }
  func add(_ line: String) { lock.withLock { stored.append(line) } }
}

private final class EmptySpeech: SpeechInput, Sendable {
  func push(_ samples: [Float]) {}
  func finish() async throws {}
  func cancel() async {}
}

private final class CueHost: HostedCaptions, @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [(String, UInt64)] = []
  private var speakerReports: [SpeakerReport] = []
  private var speakerStopCount = 0
  private var count = 0
  var cues: [(String, UInt64)] { lock.withLock { stored } }
  var speakers: [SpeakerReport] { lock.withLock { speakerReports } }
  var speakerStops: Int { lock.withLock { speakerStopCount } }
  var finals: Int { lock.withLock { count } }
  func partial(source: String, translation: String) {}
  func translationPending(source: String, startMs: UInt64, endMs: UInt64) { XCTFail("Unexpected translation") }
  func translationReady(translation: String) { XCTFail("Unexpected translation") }
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64) { lock.withLock { count += 1 } }
  func addCue(text: String, atMs: UInt64) { lock.withLock { stored.append((text, atMs)) } }
  func addSpeaker(speaker: UInt8, startMs: UInt64, endMs: UInt64) {
    lock.withLock { speakerReports.append(.timedTurn(speaker: speaker, startMs: startMs, endMs: endMs)) }
  }
  func speakersCovered(throughMs: UInt64) {
    lock.withLock { speakerReports.append(.timedCovered(throughMs: throughMs)) }
  }
  func speakerDetectionStopped() { lock.withLock { speakerStopCount += 1 } }
  func stop() {}
}
