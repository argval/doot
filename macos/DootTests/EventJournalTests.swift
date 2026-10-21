import DootCore
import XCTest

@testable import Doot

final class EventJournalTests: XCTestCase {
  func testRejectsFinalTranslationBeforeSourceFinal() {
    let journal = EventJournal { _ in }
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "Hallo", tentative: "", status: .final, revision: 1))
    XCTAssertThrowsError(try journal.verify())
  }

  func testOrderedRevisionsPreserveCommittedText() throws {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourcePartial(segment: 7, text: "hello"))
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "", tentative: "Hallo", status: .tentative, revision: 1))
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "Hallo", tentative: "", status: .committed, revision: 2))
    journal.onEvent(event: .sourceFinal(segment: 7, text: "Hello world"))
    journal.onEvent(
      event: .translation(
        segment: 7, committed: "Hallo Welt", tentative: "", status: .final, revision: 3))
    try journal.verify()
  }

  func testRejectsSkippedRevisionAndLatePartial() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourceFinal(segment: 1, text: "hello"))
    journal.onEvent(event: .sourcePartial(segment: 1, text: "hello"))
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
