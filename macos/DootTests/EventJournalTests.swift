import DootCore
import AudioToolbox
import XCTest

@testable import Doot

final class EventJournalTests: XCTestCase {
  func testCuesPassOrderChecksWithoutTakingTheSpeechLagSample() throws {
    for translating in [false, true] {
      let journal = EventJournal { _ in }
      let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
      journal.recordCapturedAudio([0.5], nanoseconds: now - 100_000_000, sampleRate: 48_000)
      journal.expectCue("[music]")
      journal.onEvent(event: .sourceFinal(segment: 1, text: translating ? "" : "[music]"))
      if translating {
        journal.onEvent(event: .translation(segment: 1, committed: "[music]", tentative: "", status: .final, revision: 1))
      }
      XCTAssertEqual(journal.captionLag.count, 0)
      XCTAssertTrue(journal.isCue(segment: 1))
      journal.onEvent(event: .sourcePartial(segment: 2, committed: "", tentative: "speech"))
      XCTAssertEqual(journal.captionLag.count, 1)
      try journal.verify()
    }
  }
  func testSpeakerLayoutRecordsOneDelayPerIdentifiedSegment() throws {
    let clock = FakeClock(now: 1_000_000_000)
    let journal = EventJournal(clock: { clock.now }) { _ in }
    let first = HistorySegment(source: "", text: "Ready?", startMs: 0, endMs: 800, speaker: 1, overlapping: false)
    let reply = HistorySegment(source: "", text: "Yes.", startMs: 800, endMs: 1_000, speaker: 2, overlapping: false)
    journal.onEvent(event: .sourceFinal(segment: 1, text: "Ready? Yes."))
    clock.now += 300_000_000
    journal.onEvent(event: .speakerLayout(segment: 1, parts: [first, reply]))
    journal.onEvent(event: .sourceFinal(segment: 2, text: "Later."))
    let unknown = HistorySegment(source: "", text: "Later.", startMs: 1_500, endMs: 2_000, speaker: nil, overlapping: false)
    journal.onEvent(event: .speakerLayout(segment: 2, parts: [unknown]))
    try journal.verify()
    XCTAssertEqual(journal.timingDiagnostics.overall.sourceFinalToSpeaker.count, 1)
    XCTAssertEqual(journal.timingDiagnostics.overall.sourceFinalToSpeaker.p50Milliseconds, 300)
  }

  func testRejectsFinalTranslationBeforeSourceFinal() {
    let journal = EventJournal { _ in }
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "Hallo", tentative: "", status: .final, revision: 1))
    XCTAssertThrowsError(try journal.verify())
  }

  func testLiveRevisionsThenFinalTranslationPass() throws {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourcePartial(segment: 7, committed: "", tentative: "hello"))
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "", tentative: "Hallo", status: .tentative, revision: 1))
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "", tentative: "Hallo Wel", status: .tentative, revision: 2))
    journal.onEvent(event: .sourceFinal(segment: 7, text: "Hello world"))
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "Hallo Welt", tentative: "", status: .final, revision: 3))
    try journal.verify()
  }

  func testEmptySourceFinalBeforeFinalTranslationIsValid() throws {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourceFinal(segment: 1, text: ""))
    journal.onEvent(
      event: .translation(
        segment: 1, committed: "Hallo", tentative: "", status: .final, revision: 1))
    try journal.verify()
  }

  func testUnavailableTranslationPassesAfterSourceFinalAndSealsSegment() throws {
    let clock = FakeClock(now: 1_000_000_000)
    let journal = EventJournal(clock: { clock.now }) { _ in }
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
    clock.now = 1_400_000_000
    journal.onEvent(event: .sourceFinal(segment: 1, text: "hello"))
    clock.now = 1_650_000_000
    journal.onEvent(
      event: .translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 1))
    try journal.verify()
    XCTAssertEqual(journal.timingDiagnostics.overall.firstSourceToFirstTranslation.count, 0)
    XCTAssertEqual(journal.timingDiagnostics.overall.sourceFinalToFinalTranslation.count, 0)

    // Any translation after unavailable violates the sealed segment invariant.
    journal.onEvent(
      event: .translation(segment: 1, committed: "Hallo", tentative: "", status: .final, revision: 2))
    XCTAssertThrowsError(try journal.verify())
  }

  func testUnavailableTranslationRejectsMissingSourceFinalAndNonEmptyText() {
    let beforeFinal = EventJournal { _ in }
    beforeFinal.onEvent(
      event: .translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 1))
    XCTAssertThrowsError(try beforeFinal.verify())

    let nonEmpty = EventJournal { _ in }
    nonEmpty.onEvent(event: .sourceFinal(segment: 1, text: "hello"))
    nonEmpty.onEvent(
      event: .translation(segment: 1, committed: "x", tentative: "", status: .unavailable, revision: 1))
    XCTAssertThrowsError(try nonEmpty.verify())
  }

  func testJournalTimingDiagnosticsIntegratesCaptureToWorkerOverlayAndSendDelays() throws {
    let clock = FakeClock(now: 1_060_000_000)
    let journal = EventJournal(clock: { clock.now }) { _ in }
    journal.attach(EngineControl(setPaused: { _ in }, sentSeconds: { 4 }, sendDelaysMs: { [42, 68, 95] }))

    // Silent chunk measures capture-to-worker without opening a speech onset.
    journal.recordCapturedAudio([0, 0.001], nanoseconds: 1_000_000_000, sampleRate: 48_000)
    // Paused chunk measures neither capture-to-worker nor onset.
    journal.setPaused(true)
    clock.now = 1_580_000_000
    journal.recordCapturedAudio([0.5], nanoseconds: 1_500_000_000, sampleRate: 48_000)
    journal.setPaused(false)

    // Resumed audible chunk starts cold onset and records capture-to-worker (80 ms).
    clock.now = 2_080_000_000
    journal.recordCapturedAudio([0.5], nanoseconds: 2_000_000_000, sampleRate: 48_000)

    // Sound cue does not consume the cold speech onset.
    clock.now = 2_400_000_000
    journal.expectCue("[music]")
    journal.onEvent(event: .sourceFinal(segment: 1, text: ""))
    journal.onEvent(
      event: .translation(segment: 1, committed: "[music]", tentative: "", status: .final, revision: 1))
    journal.recordOverlayPresented(segments: [1], at: 2_420_000_000)

    // Segment 2 claims the cold onset and completes milestones + overlay presentation.
    clock.now = 2_700_000_000
    journal.onEvent(event: .sourcePartial(segment: 2, committed: "", tentative: "hello"))
    journal.recordOverlayPresented(segments: [2], at: 2_725_000_000)
    clock.now = 2_950_000_000
    journal.onEvent(event: .sourcePartial(segment: 2, committed: "hello", tentative: " world"))
    clock.now = 3_050_000_000
    journal.onEvent(event: .translation(segment: 2, committed: "", tentative: "Hallo", status: .tentative, revision: 1))
    clock.now = 3_300_000_000
    journal.onEvent(event: .sourceFinal(segment: 2, text: "hello world"))
    clock.now = 3_500_000_000
    journal.onEvent(event: .translation(segment: 2, committed: "Hallo Welt", tentative: "", status: .final, revision: 2))
    clock.now = 4_800_000_000
    journal.onEvent(event: .speaker(segment: 2, speaker: 1))
    journal.detach()

    let diag = journal.timingDiagnostics
    XCTAssertEqual(diag.captureToWorker.count, 2)
    XCTAssertEqual(diag.captureToWorker.p50Milliseconds, 60)
    XCTAssertEqual(diag.captureToWorker.p95Milliseconds, 80)
    XCTAssertEqual(diag.captureToSend.count, 3)
    XCTAssertEqual(diag.captureToSend.p50Milliseconds, 68)
    XCTAssertEqual(diag.captureToSend.p95Milliseconds, 95)
    XCTAssertEqual(diag.cold.segmentCount, 1)
    XCTAssertEqual(diag.cold.onsetToFirstSource.p50Milliseconds, 700)
    XCTAssertEqual(diag.cold.onsetToFirstOverlay.p50Milliseconds, 725)
    XCTAssertEqual(diag.cold.eventToFirstOverlay.p50Milliseconds, 25)
    XCTAssertEqual(diag.cold.firstSourceToStable.p50Milliseconds, 250)
    XCTAssertEqual(diag.cold.firstSourceToFirstTranslation.p50Milliseconds, 350)
    XCTAssertEqual(diag.cold.sourceFinalToFinalTranslation.p50Milliseconds, 200)
    XCTAssertEqual(diag.cold.sourceFinalToSpeaker.p50Milliseconds, 1_500)
    XCTAssertEqual(journal.captionLag.count, 1)
    try journal.verify()
  }

  func testOnlyErrorsTheCoreCannotRecoverFromEndAFileImport() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .error(message: "connection failed: dns; retrying in 1 s"))
    journal.onEvent(event: .error(message: "Connection lost (closed); reconnecting"))
    XCTAssertNil(journal.engineFailure)
    let fatal = "Captions stopped: the speech service rejected the connection: bad key. Fix the setting and start again."
    journal.onEvent(event: .error(message: fatal))
    XCTAssertEqual(journal.engineFailure, fatal)
  }

  func testAnAccountProblemEndsAFileImportWithAPlainMessage() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .account(problem: .minutesUsedUp))
    XCTAssertEqual(journal.engineFailure, "The minutes of this period are used up.")
  }

  func testConnectedStatusMarksTheJournalConnected() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .status(message: "something else"))
    XCTAssertFalse(journal.isConnected)
    journal.onEvent(event: .status(message: connectedStatus()))
    XCTAssertTrue(journal.isConnected)
  }

  /// A segment may end with a source final and no translation. The quiet interval ends the wait.
  func testSegmentWithSourceFinalAndNoTranslationCompletesAfterQuiet() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
    journal.onEvent(event: .sourceFinal(segment: 1, text: "hello there"))
    XCTAssertTrue(journal.isComplete(quiet: 0))
    XCTAssertFalse(journal.isComplete(quiet: 60))
  }

  func testSegmentWithoutSourceFinalIsNeverComplete() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
    XCTAssertFalse(journal.isComplete(quiet: 0))
    journal.onEvent(event: .sourceFinal(segment: 2, text: "other"))
    XCTAssertFalse(journal.isComplete(quiet: 0))
  }

  func testRejectsSkippedRevisionAndLatePartial() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourceFinal(segment: 1, text: "hello"))
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
    journal.onEvent(
      event: .translation(
        segment: 1, committed: "Hallo", tentative: "", status: .final, revision: 2))
    XCTAssertThrowsError(try journal.verify())
  }

  func testCancellationStopsFeed() {
    let journal = EventJournal { _ in }
    journal.cancel()
    XCTAssertThrowsError(try journal.checkCancellation())
  }

  func testKeychainRoundTripAndDeletion() throws {
    let account = "test-\(UUID().uuidString)"
    defer { try? Keychain.save("", account: account) }
    try Keychain.save("test-value", account: account)
    XCTAssertEqual(try Keychain.read(account), "test-value")
    try Keychain.save("updated-value", account: account)
    XCTAssertEqual(try Keychain.read(account), "updated-value")
    try Keychain.save("", account: account)
    XCTAssertEqual(try Keychain.read(account), "")
  }
}

/// Long sessions must not grow the journal's state or message list without bound.
final class EventJournalBoundsTests: XCTestCase {
  private func complete(_ journal: EventJournal, _ id: UInt64) {
    journal.onEvent(event: .sourcePartial(segment: id, committed: "", tentative: "hi"))
    journal.onEvent(event: .sourceFinal(segment: id, text: "hi there"))
    journal.onEvent(
      event: .translation(segment: id, committed: "Hallo", tentative: "", status: .final, revision: 1))
  }

  func testStateStaysBoundedAndChecksStillPass() throws {
    let journal = EventJournal { _ in }
    for id in 1...3_000 { complete(journal, UInt64(id)) }
    XCTAssertLessThanOrEqual(journal.trackedSegmentCount, EventJournal.trackedSegments)
    try journal.verify()
    XCTAssertTrue(journal.isComplete(quiet: 0))
  }

  func testEvictedSegmentThatNeverFinishedKeepsCompletionFalse() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "stuck"))
    for id in 2...700 { complete(journal, UInt64(id)) }
    XCTAssertFalse(journal.isComplete(quiet: 0))
  }

  func testLateEventForEvictedSegmentIsIgnored() throws {
    let journal = EventJournal { _ in }
    for id in 1...700 { complete(journal, UInt64(id)) }
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "late"))
    XCTAssertLessThanOrEqual(journal.trackedSegmentCount, EventJournal.trackedSegments)
    try journal.verify()
  }

  func testProblemListIsCapped() {
    let journal = EventJournal { _ in }
    for _ in 0..<101 { journal.onEvent(event: .sourceFinal(segment: 1, text: "x")) }
    XCTAssertThrowsError(try journal.verify()) { error in
      let text = error.localizedDescription
      XCTAssertEqual(text.components(separatedBy: "; ").count, EventJournal.maxProblems + 1)
      XCTAssertTrue(text.hasSuffix("and 80 more"))
    }
  }
}

private final class FakeClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: UInt64

  init(now: UInt64) { current = now }

  var now: UInt64 {
    get { lock.withLock { current } }
    set { lock.withLock { current = newValue } }
  }
}
