import XCTest

@testable import Doot

final class SoundCuesTests: XCTestCase {
  func testNeedsTwoConfidentWindowsAndMapsClapping() {
    var filter = SoundCueFilter()
    XCTAssertNil(filter.consume(identifier: "applause", confidence: 0.85, startMs: 0, endMs: 1_000))
    let cue = filter.consume(identifier: "clapping", confidence: 0.99, startMs: 500, endMs: 1_500)
    XCTAssertEqual(cue, SoundCueFilter.Cue(label: "[applause]", startMs: 0, endMs: 1_500))
  }

  func testLowConfidenceOrUnrelatedSoundBreaksSustain() {
    var filter = SoundCueFilter()
    XCTAssertNil(filter.consume(identifier: "music", confidence: 0.9, startMs: 0, endMs: 1_000))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 0.849, startMs: 500, endMs: 1_500))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 0.9, startMs: 1_000, endMs: 2_000))
    XCTAssertNil(filter.consume(identifier: "speech", confidence: 1, startMs: 1_500, endMs: 2_500))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 0.9, startMs: 2_000, endMs: 3_000))
    XCTAssertEqual(filter.consume(identifier: "music", confidence: 0.9, startMs: 2_500, endMs: 3_500)?.label, "[music]")
  }

  func testContinuingCueDoesNotRepeatEvenAfterCooldown() {
    var filter = SoundCueFilter()
    _ = filter.consume(identifier: "laughter", confidence: 0.9, startMs: 0, endMs: 1_000)
    XCTAssertNotNil(filter.consume(identifier: "laughter", confidence: 0.9, startMs: 500, endMs: 1_500))
    for start in stride(from: 1_000, to: 30_000, by: 500) {
      XCTAssertNil(filter.consume(identifier: "laughter", confidence: 0.9, startMs: start, endMs: start + 1_000))
    }
  }

  func testCueRearmsAfterItEndsAndCooldownElapses() {
    var filter = SoundCueFilter()
    _ = filter.consume(identifier: "music", confidence: 0.9, startMs: 0, endMs: 1_000)
    XCTAssertNotNil(filter.consume(identifier: "music", confidence: 0.9, startMs: 500, endMs: 1_500))
    XCTAssertNil(filter.consume(identifier: "speech", confidence: 1, startMs: 4_000, endMs: 5_000))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 0.9, startMs: 8_000, endMs: 9_000))
    XCTAssertEqual(filter.consume(identifier: "music", confidence: 0.9, startMs: 8_500, endMs: 9_500)?.label, "[music]")
  }

  func testRejectsInvalidTimesAndConfidence() {
    var filter = SoundCueFilter()
    XCTAssertNil(filter.consume(identifier: "music", confidence: .nan, startMs: 0, endMs: 1_000))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 1, startMs: -1, endMs: 1_000))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 1, startMs: 2_000, endMs: 1_000))
    XCTAssertNil(filter.consume(identifier: "music", confidence: 0.9, startMs: 0, endMs: 1_000))
  }
}
