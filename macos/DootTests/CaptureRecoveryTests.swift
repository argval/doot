import XCTest

@testable import Doot

final class CaptureRecoveryTests: XCTestCase {
  private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
  private func supervisor() -> CaptureSupervisor { CaptureSupervisor(now: t0, callbacks: 0) }

  func testStallRestartsOnlyAfterTheLimit() {
    var s = supervisor()
    XCTAssertEqual(s.tick(now: t0 + 4, callbacks: 0, routeChanged: false), .none)
    XCTAssertEqual(s.tick(now: t0 + 6, callbacks: 0, routeChanged: false), .restart(.stalled))
  }

  func testAdvancingCallbacksNeverStall() {
    var s = supervisor()
    for second in 1...30 {
      XCTAssertEqual(
        s.tick(now: t0 + Double(second), callbacks: UInt64(second), routeChanged: false), .none)
    }
  }

  func testRouteChangeRestartsThenRetriesUntilTheTapComesBack() {
    var s = supervisor()
    XCTAssertEqual(s.tick(now: t0 + 1, callbacks: 5, routeChanged: true), .restart(.routeChanged))
    XCTAssertEqual(s.restartFailed(now: t0 + 1, error: "No output."), .none)
    XCTAssertEqual(s.tick(now: t0 + 1.5, callbacks: 0, routeChanged: false), .none)
    XCTAssertEqual(s.tick(now: t0 + 2.1, callbacks: 0, routeChanged: false), .restart(.retry))
    s.restarted(now: t0 + 2.1, callbacks: 0)
    XCTAssertFalse(s.isRecovering)
    XCTAssertEqual(s.tick(now: t0 + 3, callbacks: 1, routeChanged: false), .none)
  }

  func testGivesUpWhenNoDeviceReturns() {
    var s = supervisor()
    _ = s.tick(now: t0 + 1, callbacks: 0, routeChanged: true)
    XCTAssertEqual(s.restartFailed(now: t0 + 20, error: "No output."), .none)
    guard case .fail(let message) = s.restartFailed(now: t0 + 32, error: "No output.") else {
      return XCTFail("Expected the session to fail after the wait.")
    }
    XCTAssertTrue(message.contains("No output."))
  }

  func testRestartBudgetStopsAFlappingDevice() {
    var s = supervisor()
    for i in 0..<3 {
      let now = t0 + Double(i) * 5
      XCTAssertEqual(s.tick(now: now, callbacks: 0, routeChanged: true), .restart(.routeChanged))
      s.restarted(now: now, callbacks: 0)
    }
    guard case .fail = s.tick(now: t0 + 20, callbacks: 0, routeChanged: true) else {
      return XCTFail("The fourth restart in a minute must fail.")
    }
    // Once the window has passed, restarts are allowed again.
    XCTAssertEqual(s.tick(now: t0 + 80, callbacks: 0, routeChanged: true), .restart(.routeChanged))
  }

  func testZerosAreNotProofOfAccessButAnySignalIs() {
    var activity = AudioActivity()
    XCTAssertFalse(activity.observe([0, 0, 0, 0][...]))
    XCTAssertFalse(activity.receivedSignal)
    XCTAssertTrue(activity.observe([0, 0.001, 0][...]))
    XCTAssertTrue(activity.receivedSignal)
    XCTAssertFalse(activity.receivedAudible, "-60 dBFS noise is signal but not audible speech")
    XCTAssertFalse(activity.observe([0.5][...]), "only the first signal is reported")
    XCTAssertTrue(activity.receivedAudible)
  }
}
