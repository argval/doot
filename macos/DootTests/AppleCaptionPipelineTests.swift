import Foundation
import XCTest

@testable import Doot

final class AppleCaptionPipelineTests: XCTestCase {
  func testTimedOutFinalsKeepOriginalSpeechAndIgnoreLateTranslationsAfterResume() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in })
    await pipeline.speechFinal("before pause", startMs: 0, endMs: 100)
    _ = await translator.call(0)
    await pipeline.finishPending()
    await pipeline.speechFinal("after resume", startMs: 200, endMs: 300)
    _ = await translator.call(1)
    await translator.succeed(0, "LATE")
    await translator.succeed(1, "CURRENT")
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [
      .pending("before pause", 0, 100),
      .ready(""),
      .pending("after resume", 200, 300),
      .ready("CURRENT"),
    ])
  }

  func testSlowTranslationHasABoundedBacklogAndSavesOriginalLines() async {
    let sink = PipelineSink(), translator = ScriptedTranslator(), errors = PipelineErrors()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { errors.add($0) })
    await pipeline.speechFinal("0", startMs: 0, endMs: 1)
    _ = await translator.call(0)
    for index in 1...AppleCaptionPipeline.maximumFinals {
      await pipeline.speechFinal("\(index)", startMs: UInt64(index), endMs: UInt64(index + 1))
    }
    let pendingCount = sink.calls.filter { if case .pending = $0 { return true }; return false }.count
    let readyCount = sink.calls.filter { $0 == .ready("") }.count
    XCTAssertEqual(pendingCount, AppleCaptionPipeline.maximumFinals)
    XCTAssertEqual(readyCount, AppleCaptionPipeline.maximumFinals)
    XCTAssertEqual(sink.calls.last, .final("32", "", 32, 33))
    XCTAssertEqual(errors.count, 1)
    await translator.succeed(0, "STALE")
    await pipeline.flush()
    XCTAssertEqual(sink.calls.last, .final("32", "", 32, 33))
    await pipeline.speechFinal("continues", startMs: 33, endMs: 34)
    XCTAssertEqual(sink.calls.last, .final("continues", "", 33, 34))
  }

  func testFileImportWaitsForTheTranslatorAndKeepsTranslation() async {
    let sink = PipelineSink(), translator = ScriptedTranslator(), errors = PipelineErrors()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { errors.add($0) })
    let lines = AppleCaptionPipeline.maximumFinals / 2
    for index in 0..<lines { await pipeline.speechFinal("\(index)", startMs: UInt64(index), endMs: UInt64(index + 1)) }
    XCTAssertEqual(sink.calls.count, lines)
    XCTAssertEqual(sink.readyTranslations.count, 0)
    let resolver = Task {
      for index in 0..<lines {
        _ = await translator.call(index)
        await translator.succeed(index, "T\(index)")
      }
    }
    // The backlog is full, so this returns only after at least one line was translated.
    await pipeline.waitForCapacity()
    XCTAssertGreaterThan(sink.readyTranslations.count, 0)
    await resolver.value
    await pipeline.flush()
    XCTAssertEqual(sink.readyTranslations, (0..<lines).map { "T\($0)" })
    XCTAssertEqual(errors.count, 0)
  }

  func testTranscriptionForwardsImmediately() async {
    let sink = PipelineSink()
    let pipeline = AppleCaptionPipeline(sink: sink, onError: { _ in XCTFail("Unexpected translation error.") })
    await pipeline.speechPartial("hello")
    await pipeline.speechFinal("hello world", startMs: 20, endMs: 900)
    XCTAssertEqual(sink.calls, [.partial("hello", ""), .final("hello world", "", 20, 900)])
  }

  func testNextUtteranceEmitsSourceImmediatelyWhilePreviousFinalTranslatesAndTranslatesOnlyLatestDraft() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in XCTFail() })
    await pipeline.speechFinal("first", startMs: 0, endMs: 100)
    let first = await translator.call(0)
    XCTAssertEqual(first, "first")
    await pipeline.speechPartial("next")
    await pipeline.speechPartial("next words")
    XCTAssertEqual(sink.calls, [.pending("first", 0, 100), .partial("next", ""), .partial("next words", "")])
    let countWhileFinalInFlight = await translator.count
    XCTAssertEqual(countWhileFinalInFlight, 1)
    await translator.succeed(0, "FIRST")
    let next = await translator.call(1)
    XCTAssertEqual(next, "next words")
    XCTAssertEqual(sink.calls, [
      .pending("first", 0, 100),
      .partial("next", ""),
      .partial("next words", ""),
      .ready("FIRST"),
    ])
    await translator.succeed(1, "NEXT WORDS")
    await pipeline.flush()
    XCTAssertEqual(sink.calls.last, .partial("next words", "NEXT WORDS"))
  }

  func testPartialTranslationsCoalesceAndDropStaleText() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in XCTFail() })
    await pipeline.speechPartial("a")
    _ = await translator.call(0)
    await pipeline.speechPartial("ab")
    await pipeline.speechPartial("abc")
    let count = await translator.count
    XCTAssertEqual(count, 1)
    await translator.succeed(0, "STALE")
    let latest = await translator.call(1)
    XCTAssertEqual(latest, "abc")
    await translator.succeed(1, "ABC")
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [.partial("a", ""), .partial("ab", ""), .partial("abc", ""), .partial("abc", "ABC")])
  }

  func testFinalInvalidatesPartialEvenWhenTheTextIsIdentical() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in XCTFail() })
    await pipeline.speechPartial("same")
    _ = await translator.call(0)
    await pipeline.speechFinal("same", startMs: 0, endMs: 100)
    _ = await translator.call(1)
    await translator.succeed(0, "OLD")
    await translator.succeed(1, "FINAL")
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [.partial("same", ""), .pending("same", 0, 100), .ready("FINAL")])
  }

  func testStalePartialResolvingAfterFinalDoesNotOverwriteNextUtteranceDraft() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in XCTFail() })
    await pipeline.speechPartial("first")
    _ = await translator.call(0)
    await pipeline.speechFinal("first", startMs: 0, endMs: 100)
    _ = await translator.call(1)
    await pipeline.speechPartial("second")
    await translator.succeed(1, "FIRST")
    await translator.succeed(0, "STALE")
    let next = await translator.call(2)
    XCTAssertEqual(next, "second")
    await translator.succeed(2, "SECOND")
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [
      .partial("first", ""),
      .pending("first", 0, 100),
      .partial("second", ""),
      .ready("FIRST"),
      .partial("second", "SECOND"),
    ])
  }

  func testSeveralFinalsStayInSpeechOrderWhileNewSpeechContinues() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in XCTFail() })
    await pipeline.speechFinal("one", startMs: 0, endMs: 100)
    _ = await translator.call(0)
    await pipeline.speechPartial("two")
    await pipeline.speechFinal("two", startMs: 100, endMs: 200)
    await pipeline.speechPartial("three")
    XCTAssertEqual(sink.calls, [
      .pending("one", 0, 100),
      .partial("two", ""),
      .pending("two", 100, 200),
      .partial("three", ""),
    ])
    await translator.succeed(0, "ONE")
    let second = await translator.call(1)
    XCTAssertEqual(second, "two")
    await translator.succeed(1, "TWO")
    let third = await translator.call(2)
    XCTAssertEqual(third, "three")
    await translator.succeed(2, "THREE")
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [
      .pending("one", 0, 100),
      .partial("two", ""),
      .pending("two", 100, 200),
      .partial("three", ""),
      .ready("ONE"),
      .ready("TWO"),
      .partial("three", "THREE"),
    ])
  }

  func testFailedFinalClosesCaptionReportsOnceAndContinues() async {
    let sink = PipelineSink(), translator = ScriptedTranslator(), errors = PipelineErrors()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { errors.add($0) })
    await pipeline.speechFinal("failed", startMs: 0, endMs: 100)
    _ = await translator.call(0)
    await pipeline.speechPartial("recover")
    XCTAssertEqual(sink.calls, [.pending("failed", 0, 100), .partial("recover", "")])
    await translator.fail(0)
    _ = await translator.call(1)
    await translator.succeed(1, "RECOVER")
    await pipeline.flush()
    XCTAssertEqual(errors.count, 1)
    XCTAssertEqual(sink.calls, [
      .pending("failed", 0, 100),
      .partial("recover", ""),
      .ready(""),
      .partial("recover", "RECOVER"),
    ])
  }

  func testStopSuppressesLateTranslationsErrorsAndSpeech() async {
    let sink = PipelineSink(), translator = ScriptedTranslator(), errors = PipelineErrors()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { errors.add($0) })
    await pipeline.speechPartial("draft")
    _ = await translator.call(0)
    await pipeline.speechFinal("final", startMs: 0, endMs: 100)
    _ = await translator.call(1)
    await pipeline.stop()
    await translator.succeed(0, "LATE")
    await translator.fail(1)
    await pipeline.speechPartial("ignored")
    await pipeline.speechFinal("ignored", startMs: 100, endMs: 200)
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [.partial("draft", ""), .pending("final", 0, 100)])
    XCTAssertEqual(errors.count, 0)
  }

  func testPartialForwardsProgressiveAudioRangeAndPreservesNilOnTranslationUpdate() async {
    let sink = PipelineSink(), translator = ScriptedTranslator()
    let pipeline = AppleCaptionPipeline(sink: sink, translator: { try await translator.translate($0) }, onError: { _ in XCTFail() })
    let range = SpeechTimeRange(startMs: 200, endMs: 650)
    await pipeline.speechPartial("hello", range: range)
    _ = await translator.call(0)
    await translator.succeed(0, "hallo")
    await pipeline.flush()
    XCTAssertEqual(sink.calls, [.partial("hello", ""), .partial("hello", "hallo")])
    XCTAssertEqual(sink.partialRanges, [range, nil])
  }
}

private final class PipelineSink: CaptionSink, @unchecked Sendable {
  enum Call: Equatable {
    case partial(String, String)
    case final(String, String, UInt64, UInt64)
    case pending(String, UInt64, UInt64)
    case ready(String)
  }
  private let lock = NSLock()
  private var stored: [Call] = []
  private var storedRanges: [SpeechTimeRange?] = []
  var calls: [Call] { lock.withLock { stored } }
  var partialRanges: [SpeechTimeRange?] { lock.withLock { storedRanges } }
  var readyTranslations: [String] {
    lock.withLock {
      stored.compactMap { call in
        if case .ready(let text) = call { return text }
        return nil
      }
    }
  }
  func partial(source: String, translation: String, range: SpeechTimeRange?) {
    lock.withLock {
      stored.append(.partial(source, translation))
      storedRanges.append(range)
    }
  }
  func partial(source: String, translation: String) {
    partial(source: source, translation: translation, range: nil)
  }
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64) {
    lock.withLock { stored.append(.final(source, translation, startMs, endMs)) }
  }
  func translationPending(source: String, startMs: UInt64, endMs: UInt64) {
    lock.withLock { stored.append(.pending(source, startMs, endMs)) }
  }
  func translationReady(translation: String) {
    lock.withLock { stored.append(.ready(translation)) }
  }
}

private final class PipelineErrors: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = 0
  var count: Int { lock.withLock { stored } }
  func add(_ error: any Error) { lock.withLock { stored += 1 } }
}

/// Results stay suspended until the test resolves them, including after task cancellation.
private actor ScriptedTranslator {
  enum Failure: Error { case expected }
  private var calls: [String] = []
  private var results: [Int: CheckedContinuation<String, Error>] = [:]
  private var waiting: [Int: CheckedContinuation<String, Never>] = [:]
  var count: Int { calls.count }

  func translate(_ text: String) async throws -> String {
    let index = calls.count
    calls.append(text)
    return try await withCheckedThrowingContinuation { result in
      results[index] = result
      waiting.removeValue(forKey: index)?.resume(returning: text)
    }
  }

  func call(_ index: Int) async -> String {
    if calls.count > index { return calls[index] }
    return await withCheckedContinuation { waiting[index] = $0 }
  }

  func succeed(_ index: Int, _ text: String) { results.removeValue(forKey: index)!.resume(returning: text) }
  func fail(_ index: Int) { results.removeValue(forKey: index)!.resume(throwing: Failure.expected) }
}
