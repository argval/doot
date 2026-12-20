import DootCore
import XCTest

@testable import Doot

/// Speech and translation are fakes. The hosted engine remains the real offline core.
final class AppleRouteTests: XCTestCase {
  func testFileFeedKeepsFileTimesAcrossPauseAndFlushesIntoHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("doot-file-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = EventJournal { _ in }, speech = SpeechHarness()
    let hosted = try HostedEngine(settings: HostedSettings(srcLang: "en", dstLang: nil,
      historyDir: directory.path), listener: journal)
    let route = AppleRouteConsumer(rate: 16_000, hosted: hosted, translator: nil,
      status: { journal.captureStatus($0) }, file: true,
      makeSpeech: { rate, event, error in speech.make(rate, event, error) })
    try await route.begin()
    try await route.feed(MediaFileReader.Chunk(samples: [0.1], positionMs: 12_000))
    route.setPaused(true)
    route.setPaused(false)
    try await route.feed(MediaFileReader.Chunk(samples: [0.2], positionMs: 23_000))
    XCTAssertEqual(speech.inputs.count, 1, "File pause must keep the speech timeline.")
    XCTAssertEqual(speech.inputs[0].filePositions, [12_000, 23_000])
    XCTAssertTrue(speech.inputs[0].samples.isEmpty, "Files must use waiting feed, never dropping push.")
    journal.expectCue("[music]")
    route.addCue("[music]", atMs: 15_000)
    route.stop()
    let sessions = try historyList(dir: directory.path, query: "")
    let saved = try historyLoad(dir: directory.path, id: XCTUnwrap(sessions.first?.id))
    XCTAssertEqual(saved.segments.map(\.startMs), [12_000, 15_000, 23_000])
    XCTAssertEqual(saved.segments.filter { $0.text == "file words" }.map(\.endMs), [12_050, 23_050])
    let srt = try historyExport(dir: directory.path, id: saved.summary.id, format: .srt)
    XCTAssertTrue(srt.contains("00:00:15,000 --> 00:00:16,000"))
    XCTAssertEqual(route.sentSeconds(), 0)
    try journal.verify()
  }

  private func until(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(2)
    while !condition() {
      guard Date() < deadline else { throw SessionError.failed("Timed out waiting for the Apple fake.") }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private func route(_ speech: SpeechHarness, _ sink: HostedProbe,
    translator: AppleCaptionPipeline.Translator? = nil, timeout: Double = 0.1) -> AppleRouteConsumer {
    AppleRouteConsumer(rate: 16_000, hosted: sink, translator: translator,
      status: { sink.status($0) }, stepTimeout: timeout,
      makeSpeech: { rate, event, error in speech.make(rate, event, error) })
  }

  func testPauseSavesAnOpenCaptionResumeUsesSameHostAndStopFlushesLastWords() async throws {
    let speech = SpeechHarness(), host = HostedProbe()
    let route = route(speech, host)
    try await route.begin()
    XCTAssertTrue(try route.ready(), "Apple has no Connected event to wait for.")
    try route.push([0.1], sampleRate: 16_000)
    let first = try XCTUnwrap(speech.inputs.first)
    first.emit(.speechPartial("before pause"))
    try await until { host.partials == ["before pause"] }
    route.setPaused(true)
    try route.push([0.2], sampleRate: 16_000)
    try await until { host.finals.count == 1 }
    XCTAssertEqual(first.samples, [[0.1]], "Paused audio is dropped.")
    XCTAssertEqual(host.finals[0].source, "before pause")
    XCTAssertEqual(host.stops, 0, "Pause must keep History open.")
    route.setPaused(false)
    try await until { speech.inputs.count == 2 && (try? route.ready()) == true }
    let second = speech.inputs[1]
    second.lastWords = "last words"
    try route.push([0.3], sampleRate: 16_000)
    route.stop()
    XCTAssertEqual(host.finals.map(\.source), ["before pause", "last words"])
    XCTAssertGreaterThanOrEqual(host.finals[1].start, host.finals[0].end)
    XCTAssertEqual(second.samples, [[0.3]])
    XCTAssertEqual(host.stops, 1)
    XCTAssertEqual(route.sentSeconds(), 0)
    route.stop()
    XCTAssertEqual(host.stops, 1)
  }

  func testSampleRateRestartOffsetsFinalTimesAndRejectsOldCallbacks() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), route = route(speech, host)
    try await route.begin()
    speech.inputs[0].emit(.speechFinal("first", startMs: 100, endMs: 1_200))
    try await until { host.finals.count == 1 }
    try route.push([1], sampleRate: 48_000)
    try await until { speech.inputs.count == 2 && (try? route.ready()) == true }
    XCTAssertEqual(speech.rates, [16_000, 48_000])
    speech.inputs[0].emit(.speechFinal("late old words", startMs: 0, endMs: 500))
    speech.inputs[1].emit(.speechFinal("second", startMs: 0, endMs: 50))
    try await until { host.finals.count == 2 }
    route.stop()
    XCTAssertEqual(host.finals.map(\.source), ["first", "second"])
    XCTAssertGreaterThanOrEqual(host.finals[1].start, host.finals[0].end)
    XCTAssertGreaterThan(host.finals[1].end, host.finals[0].end)
  }

  func testStopIsBoundedWhenSpeechDoesNotFinishAndSavesTheDraft() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), route = route(speech, host)
    try await route.begin()
    let input = speech.inputs[0]
    input.holdFinish = true
    input.emit(.speechPartial("saved draft"))
    try await until { host.partials.count == 1 }
    let start = Date()
    route.stop()
    XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    XCTAssertEqual(host.finals.map(\.source), ["saved draft"])
    XCTAssertEqual(host.stops, 1)
    XCTAssertTrue(host.messages.contains { $0.contains("did not finish in time") })
    input.releaseFinish()
  }

  func testTranslationFailureReportsAndSpeechContinues() async throws {
    let speech = SpeechHarness(), host = HostedProbe()
    let route = route(speech, host, translator: { text in
      if text == "failed" { throw SessionError.failed("Translator unavailable.") }
      return "translated"
    })
    try await route.begin()
    speech.inputs[0].emit(.speechFinal("failed", startMs: 0, endMs: 100))
    speech.inputs[0].emit(.speechFinal("next", startMs: 100, endMs: 200))
    try await until { host.finals.count == 2 }
    route.stop()
    XCTAssertEqual(host.finals.map(\.translation), ["", "translated"])
    XCTAssertTrue(host.messages.contains { $0.contains("Translator unavailable") })
  }

  func testSpeechFailureReachesTheCaptureFailurePath() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), route = route(speech, host)
    try await route.begin()
    speech.inputs[0].fail(SessionError.failed("Speech unavailable."))
    XCTAssertThrowsError(try route.push([1], sampleRate: 16_000)) { error in
      XCTAssertTrue(error.localizedDescription.contains("Speech unavailable"))
    }
    route.stop()
  }

  func testQuickPauseResumeStillFinishesTheOldSessionAndStopWorksWhilePaused() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), route = route(speech, host)
    try await route.begin()
    speech.inputs[0].lastWords = "before quick pause"
    route.setPaused(true)
    route.setPaused(false)
    try await until { speech.inputs.count == 2 && (try? route.ready()) == true }
    XCTAssertEqual(host.finals.map(\.source), ["before quick pause"])
    speech.inputs[1].lastWords = "before stop"
    route.setPaused(true)
    route.stop()
    XCTAssertEqual(host.finals.map(\.source), ["before quick pause", "before stop"])
    XCTAssertEqual(host.stops, 1)
  }

  func testHungTranslationCannotDelayResumedSpeechOrChangeSavedCaptions() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), translation = HeldTranslation()
    let route = route(speech, host, translator: { await translation.translate($0) })
    try await route.begin()
    speech.inputs[0].emit(.speechFinal("before pause", startMs: 0, endMs: 100))
    try await until { translation.waiting }
    route.setPaused(true)
    try await until { host.finals.count == 1 }
    route.setPaused(false)
    try await until { speech.inputs.count == 2 && (try? route.ready()) == true }
    speech.inputs[1].emit(.speechFinal("after resume", startMs: 0, endMs: 100))
    try await until { host.finals.count == 2 }
    translation.release()
    route.stop()
    XCTAssertEqual(host.finals.map(\.source), ["before pause", "after resume"])
    XCTAssertEqual(host.finals.map(\.translation), ["", ""])
    XCTAssertTrue(host.messages.contains { $0.contains("translation did not finish in time") })
  }

  func testAutoFailsBeforeCaptureWithoutFallingBackToGemini() throws {
    let journal = EventJournal { _ in }
    XCTAssertThrowsError(try LiveSession.run(hosted: HostedSettings(srcLang: "auto", dstLang: nil, historyDir: nil),
      journal: journal, onReady: { XCTFail("Auto must fail before capture starts.") }, soundCues: false, progress: { _ in })) { error in
      guard case SessionError.settings(let message) = error else { return XCTFail("Expected Settings recovery: \(error)") }
      XCTAssertTrue(message.contains("Choose a speech language"))
    }
  }

  func testLanguageValidationDistinguishesMissingAndUnsupportedTranslation() throws {
    guard #available(macOS 26, *) else { throw XCTSkip("Apple language reports require macOS 26.") }
    let settings = HostedSettings(srcLang: "en", dstLang: "de", historyDir: nil)
    try AppleRoute.validate(settings, report: AppleLanguageReport(speech: .installed, translation: .installed))
    for (report, text) in [
      (AppleLanguageReport(speech: .unsupported), "does not support"),
      (AppleLanguageReport(speech: .installed, translation: .supported), "Download the Apple translation"),
      (AppleLanguageReport(speech: .installed, translation: .unsupported), "cannot translate"),
    ] {
      XCTAssertThrowsError(try AppleRoute.validate(settings, report: report)) { error in
        XCTAssertTrue(error.localizedDescription.contains(text))
      }
    }
  }

  func testHostedCaptionsAndCueUseTheSameJournalAndHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("doot-apple-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let journal = EventJournal { _ in }, speech = SpeechHarness()
    let hosted = try HostedEngine(settings: HostedSettings(srcLang: "en", dstLang: "de", historyDir: directory.path), listener: journal)
    let route = AppleRouteConsumer(rate: 16_000, hosted: hosted, translator: { _ in "Hallo" }, status: { journal.captureStatus($0) },
      makeSpeech: { rate, event, error in speech.make(rate, event, error) })
    try await route.begin()
    speech.inputs[0].emit(.speechFinal("hello", startMs: 0, endMs: 100))
    journal.expectCue("[music]")
    route.addCue("[music]")
    route.stop()
    try journal.verify()
    let sessions = try historyList(dir: directory.path, query: "")
    XCTAssertEqual(sessions.count, 1)
    XCTAssertEqual(sessions.first?.segmentCount, 2)
    XCTAssertFalse(journal.isConnected)
  }

  func testSlowFinalTranslationDoesNotWithholdNextSpeechPartialAndPreservesProgressiveTiming() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), translator = QueueTranslator()
    let route = route(speech, host, translator: { await translator.translate($0) }, timeout: 1)
    try await route.begin()
    speech.inputs[0].emit(.speechFinal("first", startMs: 0, endMs: 100))
    try await until { host.pendingSources == ["first"] }
    speech.inputs[0].emit(.speechPartial("next words", range: SpeechTimeRange(startMs: 120, endMs: 480)))
    try await until { host.partials == ["next words"] }
    XCTAssertEqual(host.pendingSources, ["first"])
    await translator.resolve(0, with: "FIRST")
    try await until { host.finals.count == 1 }
    await translator.resolve(1, with: "NEXT WORDS")
    route.stop()
    XCTAssertEqual(host.finals.map(\.source), ["first", "next words"])
    XCTAssertEqual(host.finals.map(\.translation), ["FIRST", "NEXT WORDS"])
    XCTAssertEqual(host.finals[0].end - host.finals[0].start, 100)
    XCTAssertEqual(host.finals[1].start - host.finals[0].start, 120)
    XCTAssertEqual(host.finals[1].end - host.finals[1].start, 360)
    XCTAssertTrue(host.pendingSources.isEmpty)
    XCTAssertEqual(host.unexpectedReadyCount, 0)
  }

  func testUnfinishedPartialPreservesProgressiveAudioTimingOnPauseAndRestartOffset() async throws {
    let speech = SpeechHarness(), host = HostedProbe(), route = route(speech, host)
    try await route.begin()
    speech.inputs[0].emit(.speechPartial("first draft", range: SpeechTimeRange(startMs: 250, endMs: 1_200)))
    try await until { host.partials == ["first draft"] }
    route.setPaused(true)
    try await until { host.finals.count == 1 }
    XCTAssertEqual(host.finals[0].source, "first draft")
    XCTAssertEqual(host.finals[0].translation, "")
    XCTAssertGreaterThanOrEqual(host.finals[0].start, 250)
    XCTAssertEqual(host.finals[0].end - host.finals[0].start, 950)
    route.setPaused(false)
    try await until { speech.inputs.count == 2 && (try? route.ready()) == true }
    speech.inputs[1].emit(.speechPartial("second draft", range: SpeechTimeRange(startMs: 100, endMs: 400)))
    try await until { host.partials.count == 2 }
    route.stop()
    XCTAssertEqual(host.finals.count, 2)
    XCTAssertEqual(host.finals[1].source, "second draft")
    XCTAssertGreaterThanOrEqual(host.finals[1].start, host.finals[0].end + 100)
    XCTAssertEqual(host.finals[1].end - host.finals[1].start, 300)
  }

  func testFileImportUnfinishedPartialKeepsProgressiveAudioRangeInsteadOfLaterChunkClock() async throws {
    let speech = SpeechHarness(), host = HostedProbe()
    let route = AppleRouteConsumer(rate: 16_000, hosted: host, translator: nil,
      status: { host.status($0) }, stepTimeout: 0.1, file: true,
      makeSpeech: { rate, event, error in speech.make(rate, event, error) })
    try await route.begin()
    try await route.feed(MediaFileReader.Chunk(samples: [0.1], positionMs: 23_000))
    speech.inputs[0].emit(.speechPartial("file draft", range: SpeechTimeRange(startMs: 12_100, endMs: 13_400)))
    try await until { host.partials == ["file draft"] }
    route.stop()
    XCTAssertEqual(host.finals.last, HostedProbe.Final(source: "file draft", translation: "", start: 12_100, end: 13_400))
  }
}

private actor QueueTranslator {
  private var calls: [String] = []
  private var pending: [Int: CheckedContinuation<String, Never>] = [:]
  private var ready: [Int: String] = [:]

  func translate(_ text: String) async -> String {
    let index = calls.count
    calls.append(text)
    if let result = ready.removeValue(forKey: index) { return result }
    return await withCheckedContinuation { pending[index] = $0 }
  }

  func resolve(_ index: Int, with text: String) {
    if let continuation = pending.removeValue(forKey: index) {
      continuation.resume(returning: text)
    } else {
      ready[index] = text
    }
  }
}

private final class HeldTranslation: @unchecked Sendable {
  private let lock = NSLock()
  private var result: CheckedContinuation<String, Never>?
  var waiting: Bool { lock.withLock { result != nil } }
  func translate(_ text: String) async -> String {
    await withCheckedContinuation { done in lock.withLock { result = done } }
  }
  func release() { lock.withLock { result?.resume(returning: "late translation"); result = nil } }
}

private final class SpeechHarness: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [(UInt32, SpeechProbe)] = []
  var inputs: [SpeechProbe] { lock.withLock { stored.map(\.1) } }
  var rates: [UInt32] { lock.withLock { stored.map(\.0) } }
  func make(_ rate: UInt32, _ event: @escaping @Sendable (AppleSpeechEvent) -> Void,
    _ error: @escaping @Sendable (any Error) -> Void) -> SpeechProbe {
    let input = SpeechProbe(event: event, error: error)
    lock.withLock { stored.append((rate, input)) }
    return input
  }
}

private final class SpeechProbe: SpeechInput, @unchecked Sendable {
  private let lock = NSLock()
  private let event: @Sendable (AppleSpeechEvent) -> Void
  let fail: @Sendable (any Error) -> Void
  private var chunks: [[Float]] = []
  private var positions: [UInt64] = []
  private var words: String?
  private var hold = false
  private var waiting: CheckedContinuation<Void, Never>?
  var samples: [[Float]] { lock.withLock { chunks } }
  var filePositions: [UInt64] { lock.withLock { positions } }
  var lastWords: String? { get { lock.withLock { words } } set { lock.withLock { words = newValue } } }
  var holdFinish: Bool { get { lock.withLock { hold } } set { lock.withLock { hold = newValue } } }
  init(event: @escaping @Sendable (AppleSpeechEvent) -> Void, error: @escaping @Sendable (any Error) -> Void) {
    self.event = event
    fail = error
  }
  func push(_ samples: [Float]) { lock.withLock { chunks.append(samples) } }
  func feed(_ samples: [Float], positionMs: UInt64) async throws {
    lock.withLock { positions.append(positionMs) }
    event(.speechFinal("file words", startMs: positionMs, endMs: positionMs + 50))
  }
  func emit(_ result: AppleSpeechEvent) { event(result) }
  func finish() async throws {
    await withCheckedContinuation { done in
      lock.withLock {
        if hold { waiting = done } else { done.resume() }
      }
    }
    if let words = lock.withLock({ words }) { event(.speechFinal(words, startMs: 0, endMs: 100)) }
  }
  func cancel() async { releaseFinish() }
  func releaseFinish() { lock.withLock { hold = false; waiting?.resume(); waiting = nil } }
}

private final class HostedProbe: HostedCaptions, @unchecked Sendable {
  struct Final: Equatable { var source: String; var translation: String; var start: UInt64; var end: UInt64 }
  private enum Segment {
    case pending(source: String, start: UInt64, end: UInt64)
    case resolved(Final)
  }
  private let lock = NSLock()
  private var drafts: [String] = []
  private var segments: [Segment] = []
  private var unexpectedReady = 0
  private var stopCount = 0
  private var statuses: [String] = []
  var partials: [String] { lock.withLock { drafts } }
  var finals: [Final] {
    lock.withLock {
      segments.compactMap { segment in
        if case .resolved(let final) = segment { return final }
        return nil
      }
    }
  }
  var pendingSources: [String] {
    lock.withLock {
      segments.compactMap { segment in
        if case .pending(let source, _, _) = segment { return source }
        return nil
      }
    }
  }
  var unexpectedReadyCount: Int { lock.withLock { unexpectedReady } }
  var stops: Int { lock.withLock { stopCount } }
  var messages: [String] { lock.withLock { statuses } }
  func status(_ message: String) { lock.withLock { statuses.append(message) } }
  func partial(source: String, translation: String) { lock.withLock { drafts.append(source) } }
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64) {
    lock.withLock { segments.append(.resolved(Final(source: source, translation: translation, start: startMs, end: endMs))) }
  }
  func translationPending(source: String, startMs: UInt64, endMs: UInt64) {
    lock.withLock { segments.append(.pending(source: source, start: startMs, end: endMs)) }
  }
  func translationReady(translation: String) {
    lock.withLock {
      guard let index = segments.firstIndex(where: { if case .pending = $0 { return true }; return false }) else {
        unexpectedReady += 1
        return
      }
      if case .pending(let source, let start, let end) = segments[index] {
        segments[index] = .resolved(Final(source: source, translation: translation, start: start, end: end))
      }
    }
  }
  func addCue(text: String, atMs: UInt64) {}
  func stop() { lock.withLock { stopCount += 1 } }
}
