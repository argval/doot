import XCTest

@testable import Doot

/// Checks the monthly ledger, the session limit, and the figures shown. No real defaults are used.
final class UsageMeterTests: XCTestCase {
  private func suite() throws -> UserDefaults {
    let name = "doot-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    addTeardownBlock { defaults.removePersistentDomain(forName: name) }
    return defaults
  }

  private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
  }

  func testMonthlyTotalAddsUpAndSurvivesANewLedger() throws {
    let defaults = try suite()
    let november = date(2026, 11, 13)
    UsageLedger(defaults: defaults, now: { november }).add(90)
    UsageLedger(defaults: defaults, now: { november }).add(30.5)
    // A new value stands for an app restart: it reads the same defaults.
    XCTAssertEqual(UsageLedger(defaults: defaults, now: { november }).monthSeconds, 120.5)
  }

  func testNewMonthStartsAtZeroAndKeepsTheOldTotal() throws {
    let defaults = try suite()
    var current = date(2026, 11, 30)
    let ledger = UsageLedger(defaults: defaults, now: { current })
    ledger.add(600)
    current = date(2026, 12, 1)
    XCTAssertEqual(ledger.monthSeconds, 0)
    ledger.add(60)
    XCTAssertEqual(ledger.monthSeconds, 60)
    current = date(2026, 11, 30)
    XCTAssertEqual(ledger.monthSeconds, 600)
  }

  func testLedgerIgnoresValuesThatAreNotUsage() throws {
    let ledger = UsageLedger(defaults: try suite(), now: { self.date(2026, 11, 1) })
    ledger.add(-5)
    ledger.add(.nan)
    ledger.add(.infinity)
    XCTAssertEqual(ledger.monthSeconds, 0)
  }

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
    XCTAssertNil(UsageFormat.estimate(seconds: 600, costPerMinute: nil), "No price means no estimate.")
    XCTAssertEqual(UsageFormat.estimate(seconds: 600, costPerMinute: 0.25), "2.50")
  }
}
