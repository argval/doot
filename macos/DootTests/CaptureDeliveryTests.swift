import AudioToolbox
import DootCore
import XCTest

@testable import Doot

final class CaptureDeliveryTests: XCTestCase {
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
  var stops = 0
  func pushAudio(samples: [Float], sampleRate: UInt32) throws { chunks.append(samples) }
  func setPaused(paused: Bool) {}
  func sentAudioSeconds() -> Double { 0 }
  func addCue(text: String) { cues.append(text) }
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
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64) { lock.withLock { count += 1 } }
  func addCue(text: String, atMs: UInt64) { lock.withLock { stored.append((text, atMs)) } }
  func stop() {}
}
