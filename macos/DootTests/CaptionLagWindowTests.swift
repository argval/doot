import AudioToolbox
import DootCore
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

/// Checks bounded metadata-only timing windows, speech regimes, and false-onset guards without reading a clock.
final class CaptionTimingTrackerTests: XCTestCase {
  private func ms(_ value: UInt64) -> UInt64 { value * 1_000_000 }

  func testTimingWindowBoundsSamplesAndFormatsPercentiles() {
    var window = TimingWindow()
    for index in 1...45 { window.record(Double(index) * 100) }
    window.record(.nan)
    window.record(.infinity)
    window.record(-10)
    XCTAssertEqual(window.samples.count, TimingWindow.capacity)
    XCTAssertEqual(window.summary.windowCount, 40)
    XCTAssertEqual(window.summary.count, 45)
    XCTAssertEqual(window.summary.p50Milliseconds, 2_500)
    XCTAssertEqual(window.summary.p95Milliseconds, 4_300)
    XCTAssertEqual(window.summary.text, "p50 2.50 s · p95 4.30 s · n=40/45")

    let send = TimingSummary.from(milliseconds: [12, 48, 25, -1, .nan])
    XCTAssertEqual(send.p50Milliseconds, 25)
    XCTAssertEqual(send.p95Milliseconds, 48)
    XCTAssertEqual(send.count, 3)
    XCTAssertEqual(send.text, "p50 25 ms · p95 48 ms · n=3")
    XCTAssertEqual(TimingSummary().text, "No samples")
  }

  func testTrackerDistinguishesColdOngoingAndPostPauseSpeechAndAllMilestones() {
    var tracker = CaptionTimingTracker()
    tracker.recordCaptureToWorker(capturedAt: ms(1_000), receivedAt: ms(1_060))
    tracker.recordCaptureToWorker(capturedAt: ms(1_050), receivedAt: ms(1_130))
    tracker.recordCaptureToWorker(capturedAt: ms(2_000), receivedAt: ms(1_900))  // clock skew ignored
    tracker.recordCaptureToWorker(capturedAt: ms(0), receivedAt: ms(3_000))  // stale > 2 s ignored

    // Pause before any speech keeps the next audible onset cold.
    tracker.recordAudible(first: ms(500), last: ms(550))
    tracker.clearOnset()

    // Segment 1: cold onset -> first source -> overlay -> stable -> first translation -> final -> speaker.
    tracker.recordAudible(first: ms(1_000), last: ms(1_050))
    tracker.recordSourcePartial(segment: 1, hasCommitted: false, hasTentative: true, at: ms(1_800))
    tracker.recordOverlayPresented(segment: 1, at: ms(1_820))
    tracker.recordOverlayPresented(segment: 1, at: ms(5_000))  // idempotent: ignored
    tracker.recordSourcePartial(segment: 1, hasCommitted: true, hasTentative: true, at: ms(2_100))
    tracker.recordTranslation(segment: 1, hasText: true, status: .tentative, at: ms(2_200))
    tracker.recordSourceFinal(segment: 1, hasText: true, at: ms(2_500))
    tracker.recordTranslation(segment: 1, hasText: true, status: .final, at: ms(2_750))
    tracker.recordSpeaker(segment: 1, at: ms(4_000))

    // Segment 2: ongoing continuous speech (no 700 ms quiet gap).
    tracker.recordAudible(first: ms(1_400), last: ms(1_450))
    tracker.recordSourcePartial(segment: 2, hasCommitted: true, hasTentative: false, at: ms(2_600))
    tracker.recordOverlayPresented(segment: 2, at: ms(2_615))
    tracker.recordSourceFinal(segment: 2, hasText: true, at: ms(2_900))
    tracker.recordTranslation(segment: 2, hasText: true, status: .final, at: ms(3_100))

    // Segment 3: post-pause speech after >= 700 ms quiet.
    tracker.recordAudible(first: ms(5_000), last: ms(5_050))
    tracker.recordSourcePartial(segment: 3, hasCommitted: false, hasTentative: true, at: ms(5_600))
    tracker.recordOverlayPresented(segment: 3, at: ms(5_610))

    // Segment 4: post-pause after user pause on warm session.
    tracker.clearOnset()
    tracker.recordAudible(first: ms(7_000), last: ms(7_050))
    tracker.recordSourcePartial(segment: 4, hasCommitted: false, hasTentative: true, at: ms(7_400))

    let summary = tracker.summary
    XCTAssertEqual(summary.captureToWorker.count, 2)
    XCTAssertEqual(summary.captureToWorker.p50Milliseconds, 60)
    XCTAssertEqual(summary.captureToWorker.p95Milliseconds, 80)

    XCTAssertEqual(summary.cold.segmentCount, 1)
    XCTAssertEqual(summary.cold.onsetToFirstSource.p50Milliseconds, 800)
    XCTAssertEqual(summary.cold.onsetToFirstOverlay.p50Milliseconds, 820)
    XCTAssertEqual(summary.cold.firstSourceToStable.p50Milliseconds, 300)
    XCTAssertEqual(summary.cold.firstSourceToFirstTranslation.p50Milliseconds, 400)
    XCTAssertEqual(summary.cold.sourceFinalToFinalTranslation.p50Milliseconds, 250)
    XCTAssertEqual(summary.cold.sourceFinalToSpeaker.p50Milliseconds, 1_500)
    XCTAssertEqual(summary.cold.eventToFirstOverlay.p50Milliseconds, 20)

    XCTAssertEqual(summary.ongoing.segmentCount, 1)
    XCTAssertEqual(summary.ongoing.onsetToFirstSource.count, 0)
    XCTAssertEqual(summary.ongoing.onsetToFirstOverlay.count, 0)
    XCTAssertEqual(summary.ongoing.firstSourceToStable.p50Milliseconds, 0)
    XCTAssertEqual(summary.ongoing.firstSourceToFirstTranslation.p50Milliseconds, 500)
    XCTAssertEqual(summary.ongoing.sourceFinalToFinalTranslation.p50Milliseconds, 200)
    XCTAssertEqual(summary.ongoing.eventToFirstOverlay.p50Milliseconds, 15)

    XCTAssertEqual(summary.postPause.segmentCount, 2)
    XCTAssertEqual(summary.postPause.onsetToFirstSource.count, 2)
    XCTAssertEqual(summary.postPause.onsetToFirstSource.p50Milliseconds, 400)
    XCTAssertEqual(summary.postPause.onsetToFirstSource.p95Milliseconds, 600)
    XCTAssertEqual(summary.postPause.onsetToFirstOverlay.p50Milliseconds, 610)
    XCTAssertEqual(summary.postPause.eventToFirstOverlay.p50Milliseconds, 10)

    XCTAssertEqual(summary.overall.segmentCount, 4)
  }

  func testTrackerPreventsFalseOnsetMatchesAndIgnoresCuesAndUnavailable() {
    var tracker = CaptionTimingTracker()
    // Warm up with segment 1.
    tracker.recordAudible(first: ms(1_000), last: ms(1_050))
    tracker.recordSourcePartial(segment: 1, hasCommitted: true, hasTentative: false, at: ms(1_500))

    // New post-pause onset at 5_000 ms.
    tracker.recordAudible(first: ms(5_000), last: ms(5_050))
    // Text that predates the sound must not consume it.
    tracker.recordSourcePartial(segment: 2, hasCommitted: false, hasTentative: true, at: ms(4_990))
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstSource.count, 0)
    XCTAssertEqual(tracker.summary.ongoing.segmentCount, 1)

    // Sound cue must not steal the onset or record overlay metrics.
    tracker.markCue(segment: 3)
    tracker.recordOverlayPresented(segment: 3, at: ms(5_100))

    // Real post-pause utterance matches the preserved 5_000 ms onset.
    tracker.recordSourcePartial(segment: 4, hasCommitted: false, hasTentative: true, at: ms(5_500))
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstSource.count, 1)
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstSource.p50Milliseconds, 500)

    // Unavailable translation closes without recording translation timing samples.
    tracker.recordSourceFinal(segment: 4, hasText: true, at: ms(5_900))
    tracker.recordTranslation(segment: 4, hasText: false, status: .unavailable, at: ms(6_100))
    XCTAssertEqual(tracker.summary.overall.firstSourceToFirstTranslation.count, 0)
    XCTAssertEqual(tracker.summary.overall.sourceFinalToFinalTranslation.count, 0)

    // Empty sourceFinal + non-cue final translation consumes onset so it cannot leak to segment 6,
    // without fabricating onsetToFirstSource.
    tracker.recordAudible(first: ms(10_000), last: ms(10_050))
    tracker.recordSourceFinal(segment: 5, hasText: false, at: ms(10_400))
    tracker.recordTranslation(segment: 5, hasText: true, status: .final, at: ms(10_550))
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstSource.count, 1)
    XCTAssertEqual(tracker.summary.postPause.sourceFinalToFinalTranslation.p50Milliseconds, 150)
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstTranslation.p50Milliseconds, 550)

    tracker.recordSourcePartial(segment: 6, hasCommitted: true, hasTentative: false, at: ms(10_900))
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstSource.count, 1)
    XCTAssertEqual(tracker.summary.ongoing.segmentCount, 2)

    // Stale onset (> 15 s) is discarded without making a sample.
    tracker.recordAudible(first: ms(15_000), last: ms(15_050))
    tracker.recordSourcePartial(segment: 7, hasCommitted: true, hasTentative: false, at: ms(30_001))
    XCTAssertEqual(tracker.summary.postPause.onsetToFirstSource.count, 1)
  }

  func testFastTranslationCanArriveBeforeTheTranscript() {
    var tracker = CaptionTimingTracker()
    tracker.recordAudible(first: ms(50), last: ms(54))
    tracker.recordTranslation(segment: 1, hasText: true, status: .tentative, at: ms(60))
    tracker.recordSourcePartial(segment: 1, hasCommitted: false, hasTentative: true, at: ms(80))
    XCTAssertEqual(tracker.summary.cold.onsetToFirstTranslation.p50Milliseconds, 10)
    XCTAssertEqual(tracker.summary.cold.onsetToFirstSource.p50Milliseconds, 30)
    XCTAssertEqual(tracker.summary.cold.firstSourceToFirstTranslation.count, 0)
  }

  func testTrackerBoundsTrackedSegments() {
    var tracker = CaptionTimingTracker()
    for id in UInt64(1)...700 {
      tracker.recordSourcePartial(segment: id, hasCommitted: true, hasTentative: false, at: ms(id * 100))
      tracker.recordSourceFinal(segment: id, hasText: true, at: ms(id * 100 + 20))
    }
    XCTAssertLessThanOrEqual(tracker.trackedSegmentCount, CaptionTimingTracker.trackedSegments)
  }
}
