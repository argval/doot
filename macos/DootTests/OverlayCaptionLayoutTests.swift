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
    let bar = CaptionOverlayView.finishedBarColor
    XCTAssertEqual(bar(1), DootStyle.accent)
    XCTAssertEqual(bar(2), DootStyle.ink)
    XCTAssertEqual(bar(3), DootStyle.olive)
    for other in [nil, 4, 8] as [UInt8?] { XCTAssertEqual(bar(other), DootStyle.ink.opacity(0.3)) }
  }
}
