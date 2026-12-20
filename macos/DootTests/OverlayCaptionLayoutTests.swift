import XCTest

@testable import Doot

final class OverlayCaptionLayoutTests: XCTestCase {
  func testAnOverflowingCaptionKeepsTheNewestLinesOfItsSource() {
    // A long translation and a long source line in a bar that fits two rows plus two source rows.
    let tail = OverlayCaptionLayout.tailSplit(
      maxHeight: 102, lineHeight: 30, sourceHeight: 60, sourceLineHeight: 20, gap: 2)
    XCTAssertEqual(tail, OverlayCaptionTail(translation: 60, source: 40))
  }

  func testAShortSourceUsesItsOwnHeight() {
    let tail = OverlayCaptionLayout.tailSplit(
      maxHeight: 96, lineHeight: 30, sourceHeight: 20, sourceLineHeight: 20, gap: 2)
    XCTAssertEqual(tail, OverlayCaptionTail(translation: 60, source: 20))
  }

  func testATightBarGivesTheSourceOneLineBeforeDroppingIt() {
    let oneLine = OverlayCaptionLayout.tailSplit(
      maxHeight: 55, lineHeight: 30, sourceHeight: 60, sourceLineHeight: 20, gap: 2)
    XCTAssertEqual(oneLine, OverlayCaptionTail(translation: 30, source: 20))
    let none = OverlayCaptionLayout.tailSplit(
      maxHeight: 40, lineHeight: 30, sourceHeight: 60, sourceLineHeight: 20, gap: 2)
    XCTAssertEqual(none, OverlayCaptionTail(translation: 30, source: 0))
  }

  func testWithoutASourceTheTranslationShowsWholeLinesOnly() {
    let tail = OverlayCaptionLayout.tailSplit(
      maxHeight: 100, lineHeight: 30, sourceHeight: 0, sourceLineHeight: 20, gap: 2)
    XCTAssertEqual(tail, OverlayCaptionTail(translation: 90, source: 0))
  }

  func testPreviousLongCaptionKeepsItsEndingVisibleWhenNextCaptionAppears() {
    let placements = OverlayCaptionLayout.placements(
      heights: [120, 30], viewport: 100, spacing: 8, lineHeight: 30)
    XCTAssertEqual(placements, [
      OverlayCaptionPlacement(index: 0, clip: .latestTail(maxHeight: 62)),
      OverlayCaptionPlacement(index: 1, clip: .full),
    ])

    let bothOverflow = OverlayCaptionLayout.placements(
      heights: [120, 90], viewport: 100, spacing: 8, lineHeight: 30)
    XCTAssertEqual(bothOverflow, [
      OverlayCaptionPlacement(index: 0, clip: .latestTail(maxHeight: 32)),
      OverlayCaptionPlacement(index: 1, clip: .latestTail(maxHeight: 60)),
    ])

    let bothFit = OverlayCaptionLayout.placements(
      heights: [30, 30], viewport: 100, spacing: 8, lineHeight: 30)
    XCTAssertEqual(bothFit, [
      OverlayCaptionPlacement(index: 0, clip: .full),
      OverlayCaptionPlacement(index: 1, clip: .full),
    ])

    let tooShortForTwo = OverlayCaptionLayout.placements(
      heights: [120, 30], viewport: 60, spacing: 8, lineHeight: 30)
    XCTAssertEqual(tooShortForTwo, [
      OverlayCaptionPlacement(index: 1, clip: .full),
    ])
  }

  func testFinishedBarColourFollowsTheSpeaker() {
    let bar = CaptionOverlayView.finishedBarColor(speaker:)
    let colors = (UInt8(1)...8).map { bar($0) }
    XCTAssertEqual(bar(1), DootStyle.accent)
    XCTAssertEqual(bar(2), DootStyle.ink)
    XCTAssertEqual(bar(3), DootStyle.olive)
    XCTAssertEqual(Set(colors).count, 8, "Speakers 1 through 8 each have a distinct colour.")
    XCTAssertFalse(colors.contains(DootStyle.ink.opacity(0.3)))
    XCTAssertFalse(colors.contains(DootStyle.warning))
    for other in [nil, 0, 9] as [UInt8?] { XCTAssertEqual(bar(other), DootStyle.ink.opacity(0.3)) }

    XCTAssertEqual(CaptionOverlayView.finishedBarColor(for: .unknown), DootStyle.ink.opacity(0.3))
    XCTAssertEqual(CaptionOverlayView.finishedBarColor(for: .confirmed(8)), DootStyle.speakerMint)
    XCTAssertEqual(CaptionOverlayView.finishedBarColor(for: .overlapping), DootStyle.warning)
  }

  func testSpeakerVisualCuesAndVoiceOverCoverSpeakersOneToEightOverlapAndUnknown() {
    let live = CaptionLine(id: 1, source: .live(committed: "Hello", tentative: ""), speakerIdentity: .confirmed(1))
    XCTAssertNil(CaptionOverlayView.speakerVisualCue(for: live))
    XCTAssertEqual(CaptionOverlayView.accessibilityLabel(for: live), "Hello")

    let unknown = CaptionLine(id: 2, source: .final("Unknown speaker"), speakerIdentity: .unknown)
    XCTAssertNil(CaptionOverlayView.speakerVisualCue(for: unknown))
    XCTAssertEqual(CaptionOverlayView.accessibilityLabel(for: unknown), "Unknown speaker")
    XCTAssertNil(SpeakerIdentity.unknown.historyLabel)
    let uncertain = CaptionLine(id: 3, partIndex: 0, source: .final("Hello"))
    XCTAssertEqual(CaptionOverlayView.speakerVisualCue(for: uncertain), .speaker(label: "?"))
    XCTAssertEqual(CaptionOverlayView.accessibilityLabel(for: uncertain), "Unknown speaker: Hello")
    XCTAssertEqual(CaptionOverlayView.textInset(for: [live], labelsEnabled: true), CaptionOverlayView.speakerCueInset)

    for speaker in UInt8(1)...8 {
      let line = CaptionLine(id: UInt64(speaker + 10), source: .final("Hi"), speakerIdentity: .confirmed(speaker))
      XCTAssertEqual(CaptionOverlayView.speakerVisualCue(for: line), .speaker(label: "S\(speaker)"))
      XCTAssertEqual(CaptionOverlayView.accessibilityLabel(for: line), "Speaker \(speaker): Hi")
      XCTAssertEqual(line.speakerIdentity.historyLabel, "Speaker \(speaker)")
    }

    let overlapping = CaptionLine(id: 20, source: .final("Both talking"), speakerIdentity: .overlapping)
    XCTAssertEqual(CaptionOverlayView.speakerVisualCue(for: overlapping), .overlapping(symbol: "person.2.fill"))
    XCTAssertEqual(CaptionOverlayView.accessibilityLabel(for: overlapping), "Overlapping speakers: Both talking")
    XCTAssertEqual(SpeakerIdentity.overlapping.historyLabel, "Overlapping")
  }

  func testTextInsetAndPresentedSegmentIDsHandleSplitRows() {
    let unknown = CaptionLine(id: 1, source: .final("First"))
    XCTAssertEqual(CaptionOverlayView.textInset(for: [unknown]), CaptionOverlayView.captionTextInset)

    let split0 = CaptionLine(id: 2, partIndex: 0, source: .final("Question?"), speakerIdentity: .confirmed(1))
    let split1 = CaptionLine(id: 2, partIndex: 1, source: .final("Answer."), speakerIdentity: .confirmed(8))
    let faded = CaptionLine(id: 3, source: .final("Faded"), faded: true, speakerIdentity: .overlapping)
    let lines = [unknown, split0, split1, faded]

    XCTAssertEqual(CaptionOverlayView.textInset(for: lines), CaptionOverlayView.speakerCueInset)
    let placements = lines.indices.map { OverlayCaptionPlacement(index: $0, clip: .full) }
    XCTAssertEqual(
      CaptionOverlayView.presentedSegmentIDs(lines: lines, placements: placements),
      [1, 2],
      "Split parts report their parent segment ID once in display order, skipping faded rows.")
  }
}
