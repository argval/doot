import AudioToolbox
import XCTest

@testable import Doot

/// Checks the pure lag logic with fixed times. No clock is read.
final class CaptionLagWindowTests: XCTestCase {
  private func ms(_ value: UInt64) -> UInt64 { value * 1_000_000 }

  /// Makes one sample of `lag` milliseconds: an onset at `start`, then text for `segment`.
  private func sample(_ window: inout CaptionLagWindow, segment: UInt64, start: UInt64, lag: UInt64) {
    window.recordAudible(first: ms(start), last: ms(start))
    window.recordText(segment: segment, at: ms(start + lag))
  }

  func testClearingTheOnsetStopsAPausedSoundFromMakingASample() {
    var window = CaptionLagWindow()
    window.recordAudible(first: ms(0), last: ms(0))
    window.clearOnset()
    XCTAssertNil(window.recordText(segment: 1, at: ms(500)))
    XCTAssertEqual(window.summary.count, 0)
  }

  func testPercentilesUseNearestRank() {
    var window = CaptionLagWindow()
    for index in 1...20 { sample(&window, segment: UInt64(index), start: UInt64(index) * 5_000, lag: UInt64(index) * 100) }
    XCTAssertEqual(window.summary.count, 20)
    XCTAssertEqual(window.summary.p50Milliseconds, 1_000)
    XCTAssertEqual(window.summary.p95Milliseconds, 1_900)
  }

  func testWindowKeepsTheLatest40Samples() {
    var window = CaptionLagWindow()
    for index in 1...45 { sample(&window, segment: UInt64(index), start: UInt64(index) * 5_000, lag: UInt64(index) * 100) }
    XCTAssertEqual(CaptionLagWindow.capacity, 40)
    XCTAssertEqual(window.samples.count, 40)
    XCTAssertEqual(window.samples.first, 600)
    XCTAssertEqual(window.samples.last, 4_500)
  }

  func testSegmentWithoutAnOnsetMakesNoSample() {
    var window = CaptionLagWindow()
    XCTAssertNil(window.recordText(segment: 1, at: ms(1_000)))
    XCTAssertEqual(window.summary.count, 0)
  }

  func testEachOnsetMakesOneSample() {
    var window = CaptionLagWindow()
    window.recordAudible(first: ms(0), last: ms(0))
    XCTAssertEqual(window.recordText(segment: 1, at: ms(900)), 900)
    XCTAssertNil(window.recordText(segment: 2, at: ms(1_500)), "Continuous speech has no onset for segment 2.")
  }

  func testOnlyTheFirstTextOfASegmentCounts() {
    var window = CaptionLagWindow()
    XCTAssertNil(window.recordText(segment: 1, at: ms(100)))
    window.recordAudible(first: ms(2_000), last: ms(2_000))
    XCTAssertNil(window.recordText(segment: 1, at: ms(2_500)), "Segment 1 already had its first text.")
    XCTAssertNil(window.recordText(segment: 0, at: ms(2_600)), "An older segment is never new.")
    XCTAssertEqual(window.recordText(segment: 2, at: ms(2_700)), 700)
  }

  func testShortPauseIsNotANewOnset() {
    var window = CaptionLagWindow()
    window.recordAudible(first: ms(0), last: ms(100))
    window.recordAudible(first: ms(699 + 100), last: ms(900))  // 699 ms of quiet: same sound
    XCTAssertEqual(window.recordText(segment: 1, at: ms(1_000)), 1_000)
    window.recordAudible(first: ms(900 + 700), last: ms(1_600))  // 700 ms of quiet: new onset
    XCTAssertEqual(window.recordText(segment: 2, at: ms(2_000)), 400)
  }

  func testNewerOnsetReplacesAnUnusedOne() {
    var window = CaptionLagWindow()
    window.recordAudible(first: ms(0), last: ms(0))
    window.recordAudible(first: ms(10_000), last: ms(10_000))
    XCTAssertEqual(window.recordText(segment: 1, at: ms(11_200)), 1_200)
  }

  func testRejectsAbsurdSamples() {
    var window = CaptionLagWindow()
    window.recordAudible(first: ms(10_000), last: ms(10_000))
    XCTAssertNil(window.recordText(segment: 1, at: ms(9_000)), "Text before the onset is negative.")
    XCTAssertEqual(window.recordText(segment: 2, at: ms(10_500)), 500, "The onset stays for a later segment.")
    window.recordAudible(first: ms(20_000), last: ms(20_000))
    XCTAssertNil(window.recordText(segment: 3, at: ms(35_001)), "More than 15 s is a missed match.")
    XCTAssertEqual(window.summary.count, 1)
    window.recordAudible(first: ms(40_000), last: ms(40_000))
    XCTAssertEqual(window.recordText(segment: 4, at: ms(55_000)), 15_000, "Exactly 15 s is allowed.")
  }

  func testRecentMedianUsesTheNewestFiveSamples() {
    var window = CaptionLagWindow()
    sample(&window, segment: 1, start: 0, lag: 9_000)
    sample(&window, segment: 2, start: 20_000, lag: 4_000)
    XCTAssertNil(window.summary.recentMedianMilliseconds, "Two samples are not enough.")
    sample(&window, segment: 3, start: 40_000, lag: 1_000)
    XCTAssertEqual(window.summary.recentMedianMilliseconds, 4_000)
    for index in 4...6 { sample(&window, segment: UInt64(index), start: UInt64(index) * 20_000, lag: 1_000) }
    XCTAssertEqual(window.summary.recentMedianMilliseconds, 1_000, "The 9 s sample is older than the newest five.")
  }

  func testLateNoteShowsAtThreeSecondsAndHidesBelowTwoAndAHalf() {
    let late = { (median: Double?, showing: Bool) in
      CaptionLagSummary(recentMedianMilliseconds: median).lateSeconds(showing: showing)
    }
    XCTAssertNil(late(nil, false), "Too few samples show nothing.")
    XCTAssertNil(late(2_999, false))
    XCTAssertEqual(late(3_000, false), 3)
    XCTAssertEqual(late(4_600, false), 5, "Rounded to a whole second.")
    XCTAssertEqual(late(2_600, true), 3, "A showing note stays until the median drops below 2.5 s.")
    XCTAssertEqual(late(2_500, true), 3)
    XCTAssertNil(late(2_499, true))
    XCTAssertNil(late(2_600, false), "A hidden note does not come back below 3 s.")
    XCTAssertNil(late(nil, true))
  }

  func testSummaryText() {
    XCTAssertEqual(CaptionLagSummary().text, "Not enough data yet · 0 of 3 samples")
    XCTAssertEqual(
      CaptionLagSummary(p50Milliseconds: 900, p95Milliseconds: 1_600, count: 2).text,
      "Not enough data yet · 2 of 3 samples")
    XCTAssertEqual(
      CaptionLagSummary(p50Milliseconds: 900, p95Milliseconds: 1_600, count: 12).text,
      "p50 0.9 s · p95 1.6 s · 12 samples")
  }
}

/// Checks that the journal ignores audio heard while paused. The engine is a fake.
final class JournalPauseTests: XCTestCase {
  func testAudibleSoundWhilePausedMakesNoLagSampleButSoundAfterResumeDoes() {
    let journal = EventJournal { _ in }
    let calls = PauseCalls()
    journal.attach(EngineControl(setPaused: { calls.add($0) }, sentSeconds: { 12 }))
    let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
    journal.setPaused(true)
    XCTAssertTrue(journal.isPaused)
    journal.recordCapturedAudio([0.5], nanoseconds: now - 300_000_000, sampleRate: 48_000)
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "heard while paused"))
    XCTAssertEqual(journal.captionLag.count, 0)
    journal.setPaused(false)
    XCTAssertFalse(journal.isPaused)
    journal.recordCapturedAudio([0.5], nanoseconds: now - 200_000_000, sampleRate: 48_000)
    journal.onEvent(event: .sourcePartial(segment: 2, committed: "", tentative: "after resume"))
    XCTAssertEqual(journal.captionLag.count, 1)
    XCTAssertEqual(journal.sentSeconds, 12)
    XCTAssertEqual(calls.values, [true, false])
  }

  func testSilenceWarningIsHiddenWhilePaused() {
    var snapshot = SessionSnapshot(phase: .capturing)
    snapshot.audioWarning = CaptionFailure(message: "Only silence.")
    XCTAssertNotNil(snapshot.banner)
    snapshot.phase = .paused
    XCTAssertNil(snapshot.banner)
    snapshot.failure = CaptionFailure(message: "Rejected.")
    XCTAssertEqual(snapshot.banner?.message, "Rejected.", "A failure still shows.")
  }
}

private final class PauseCalls: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [Bool] = []
  func add(_ value: Bool) { lock.lock(); stored.append(value); lock.unlock() }
  var values: [Bool] { lock.lock(); defer { lock.unlock() }; return stored }
}
