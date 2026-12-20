import AudioToolbox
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
  var afterFinish: @Sendable () -> Void = {}
  var afterStop: @Sendable () -> Void = {}
  var cancelled: Bool { lock.withLock { didCancel } }
  init(_ report: @escaping SpeakerDetector.OnReport, _ error: @escaping @Sendable (any Error) -> Void) {
    self.report = report; self.error = error
  }
  func push(_ samples: [Float], sampleRate: UInt32) { chunks.append((samples, sampleRate)) }
  func cancel() { lock.withLock { didCancel = true } }
  func finish() async { afterFinish(); afterStop() }
}

private final class CaptureLogs: @unchecked Sendable {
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
  private var count = 0
  var cues: [(String, UInt64)] { lock.withLock { stored } }
  var finals: Int { lock.withLock { count } }
  func partial(source: String, translation: String) {}
  func translationPending(source: String, startMs: UInt64, endMs: UInt64) { XCTFail("Unexpected translation") }
  func translationReady(translation: String) { XCTFail("Unexpected translation") }
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64) { lock.withLock { count += 1 } }
  func addCue(text: String, atMs: UInt64) { lock.withLock { stored.append((text, atMs)) } }
  func stop() {}
}
