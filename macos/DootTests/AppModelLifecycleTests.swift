import DootCore
import XCTest

@testable import Doot

/// Drives AppModel with a fake capture worker, so no audio, provider, or Keychain is touched.
@MainActor
final class AppModelLifecycleTests: XCTestCase {
  private func until(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(3)
    while !condition() {
      guard Date() < deadline else { return XCTFail("Timed out waiting for \(what).") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  /// Blocks the fake worker until the journal is cancelled, like the real loop.
  private nonisolated static func waitForCancel(_ journal: EventJournal) throws {
    while true {
      try journal.checkCancellation()
      Thread.sleep(forTimeInterval: 0.005)
    }
  }

  func testStopWhileStartingEndsIdleWithoutFailure() async throws {
    let model = AppModel { _, journal, _, _ in try Self.waitForCancel(journal) }
    model.start()
    XCTAssertEqual(model.snapshot.phase, .starting)
    model.stop()
    XCTAssertEqual(model.snapshot.phase, .stopping)
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.failure)
  }

  func testSecondStartWhileActiveIsIgnored() async throws {
    let calls = Counter()
    let model = AppModel { _, journal, _, _ in
      calls.increment()
      try Self.waitForCancel(journal)
    }
    model.start()
    model.start()
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertEqual(calls.value, 1)
  }

  func testPermissionFailureOffersPrivacySettings() async throws {
    let model = AppModel { _, _, _, _ in throw SessionError.audioAccess("Tap denied.") }
    model.start()
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure, CaptionFailure(message: "Tap denied.", recovery: .audioPermissions))
  }

  func testOtherFailureOffersRetryAndRestartClearsIt() async throws {
    let model = AppModel { _, _, _, _ in throw SessionError.failed("No output device.") }
    model.start()
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure?.recovery, .retry)
    model.start()
    XCTAssertEqual(model.snapshot.phase, .starting)
    XCTAssertNil(model.snapshot.failure)
    try await until("second failure") { model.snapshot.phase == .failed }
  }

  func testErrorAfterUserStopIsLoggedNotShown() async throws {
    let model = AppModel { _, journal, _, _ in
      do { try Self.waitForCancel(journal) } catch { throw SessionError.failed("Teardown broke.") }
    }
    model.start()
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.failure)
    try await until("log line") { model.eventLog.contains { $0.contains("Teardown broke.") } }
  }

  func testNoSignalWarningDoesNotHideAFailureAndClears() async throws {
    let seen = JournalBox()
    let model = AppModel { _, journal, _, _ in
      seen.journal = journal
      try Self.waitForCancel(journal)
    }
    model.start()
    try await until("journal") { seen.journal != nil }
    let journal = try XCTUnwrap(seen.journal)
    journal.reportNoSignal(true)
    try await until("warning") { model.snapshot.audioWarning != nil }
    XCTAssertEqual(model.snapshot.audioWarning?.recovery, .audioPermissions)
    XCTAssertFalse(model.snapshot.audioWarning?.message.contains("denied") ?? true,
                   "Silence must not be reported as denied permission.")
    journal.onEvent(event: .error(message: "Provider rejected the key."))
    try await until("failure") { model.snapshot.failure != nil }
    XCTAssertEqual(model.snapshot.banner?.message, "Provider rejected the key.")
    journal.reportNoSignal(false)
    try await until("warning cleared") { model.snapshot.audioWarning == nil }
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
  }

  func testStillStoppingNoticeNamesTheWait() async throws {
    let release = DispatchSemaphore(value: 0)
    let model = AppModel { _, _, _, _ in release.wait() }
    model.stopNoticeDelay = .milliseconds(30)
    model.start()
    model.stop()
    try await until("notice") { model.snapshot.notice?.contains("Still stopping") == true }
    release.signal()
    try await until("idle") { model.snapshot.phase == .idle }
  }

  func testQuitDoesNotWaitForeverOnAHungWorker() async throws {
    let release = DispatchSemaphore(value: 0)
    let model = AppModel { _, _, _, _ in release.wait() }
    model.start()
    let began = Date()
    await model.shutdown(timeout: .milliseconds(150))
    XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    XCTAssertTrue(model.quitting)
    release.signal()
    try await until("idle") { model.snapshot.phase == .idle }
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.lock(); count += 1; lock.unlock() }
  var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class JournalBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: EventJournal?
  var journal: EventJournal? {
    get { lock.lock(); defer { lock.unlock() }; return stored }
    set { lock.lock(); stored = newValue; lock.unlock() }
  }
}
