import XCTest

@testable import Doot

/// Checks the session limit and the figures shown.
final class UsageMeterTests: XCTestCase {
  func testSessionLimitIsOffForZeroAndGrantsAFreshIntervalAfterResume() {
    var limit = SessionLimit()
    XCTAssertFalse(limit.reached(sent: 99_999, minutes: 0))
    XCTAssertFalse(limit.reached(sent: 29 * 60, minutes: 30))
    XCTAssertTrue(limit.reached(sent: 30 * 60, minutes: 30))
    limit.restart(at: 30 * 60)
    XCTAssertFalse(limit.reached(sent: 59 * 60, minutes: 30))
    XCTAssertTrue(limit.reached(sent: 60 * 60, minutes: 30))
  }

  func testFiguresAreReadable() {
    XCTAssertEqual(UsageFormat.duration(45.9), "45 s")
    XCTAssertEqual(UsageFormat.duration(125), "2 min 05 s")
  }
}
