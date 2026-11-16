import DootCore
import XCTest

@testable import Doot

final class CaptionStoreTests: XCTestCase {
  func testCueDoesNotFinishOrReplaceTheOpenSpeechCaption() {
    for translating in [false, true] {
      var store = CaptionStore()
      store.accept(.sourcePartial(segment: 1, committed: "", tentative: "speaking"))
      store.accept(.sourceFinal(segment: 2, text: translating ? "" : "[applause]"))
      if translating {
        store.accept(.translation(segment: 2, committed: "[applause]", tentative: "", status: .final, revision: 1))
      }
      store.accept(.sourcePartial(segment: 1, committed: "", tentative: "speaking continues"))
      XCTAssertEqual(store.lines.map(\.text), ["speaking continues", "[applause]"])
      XCTAssertTrue(store.lines[0].isLive)
      XCTAssertFalse(store.lines[1].isLive)
    }
  }
  func testEmptySourceFinalDoesNotCreateABlankLine() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: ""))
    XCTAssertTrue(store.lines.isEmpty)
    store.accept(.translation(segment: 1, committed: "Hallo", tentative: "", status: .final, revision: 1))
    XCTAssertEqual(store.lines.map(\.text), ["Hallo"])
  }

  func testEmptySourceFinalKeepsThePartialText() {
    var store = CaptionStore()
    store.accept(.sourcePartial(segment: 1, committed: "", tentative: "hello"))
    store.accept(.sourceFinal(segment: 1, text: ""))
    XCTAssertEqual(store.lines.first?.sourceText, "hello")
    XCTAssertEqual(store.lines.first?.sourceFinal, true)
  }

  func testSourceCommittedPartOnlyGrowsUntilTheFinal() {
    var store = CaptionStore()
    store.accept(.sourcePartial(segment: 1, committed: "", tentative: "He shoots"))
    XCTAssertTrue(store.accept(.sourcePartial(segment: 1, committed: "He shoots", tentative: " the bal")))
    XCTAssertEqual(store.lines[0].sourceCommitted, "He shoots")
    XCTAssertEqual(store.lines[0].text, "He shoots the bal")
    XCTAssertFalse(store.accept(.sourcePartial(segment: 1, committed: "He", tentative: " shot")),
                   "A committed part that does not extend the shown one is rejected.")
    XCTAssertEqual(store.lines[0].text, "He shoots the bal")
    store.accept(.sourceFinal(segment: 1, text: "He shot the ball."))
    XCTAssertEqual(store.lines[0].sourceCommitted, "He shot the ball.", "The final replaces everything.")
    XCTAssertEqual(store.lines[0].sourceTentative, "")
    XCTAssertFalse(store.lines[0].isLive)
  }

  func testLiveTranslationKeepsWholeTextTentativeUntilFinal() {
    var store = CaptionStore()
    store.accept(.translation(segment: 1, committed: "", tentative: "Hal", status: .tentative, revision: 1))
    store.accept(.translation(segment: 1, committed: "", tentative: "Hallo", status: .tentative, revision: 2))
    XCTAssertEqual(store.lines.first?.text, "Hallo")
    XCTAssertEqual(store.lines.first?.isLive, true)
    store.accept(.translation(segment: 1, committed: "Hallo", tentative: "", status: .final, revision: 3))
    XCTAssertEqual(store.lines.first?.isLive, false)
  }

  func testSpeakerIsSetOnAShownLine() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: "hello"))
    XCTAssertTrue(store.accept(.speaker(segment: 1, speaker: 2)))
    XCTAssertEqual(store.lines.first?.speaker, 2)
    XCTAssertFalse(store.accept(.speaker(segment: 1, speaker: 2)), "The same label changes nothing.")
  }

  func testSpeakerForAnUnknownOrEvictedSegmentIsIgnored() {
    var store = CaptionStore()
    XCTAssertFalse(store.accept(.speaker(segment: 5, speaker: 1)))
    XCTAssertTrue(store.lines.isEmpty)
    store.accept(.sourceFinal(segment: 6, text: "six"))
    XCTAssertFalse(store.accept(.speaker(segment: 5, speaker: 1)))
    XCTAssertEqual(store.lines.map(\.id), [6])
    for id in UInt64(7)...9 { store.accept(.sourceFinal(segment: id, text: "line")) }
    XCTAssertEqual(store.lines.map(\.id), [7, 8, 9], "Segment 6 is evicted.")
    XCTAssertFalse(store.accept(.speaker(segment: 6, speaker: 1)))
    XCTAssertEqual(store.lines.map(\.id), [7, 8, 9])
    store.accept(.sourceFinal(segment: 10, text: "ten"))
    XCTAssertEqual(store.lines.map(\.id), [8, 9, 10], "A speaker event for an old segment did not move the newest one.")
  }

  func testSpeakerDoesNotRefreshTheLine() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: "hello"))
    let shown = store.lines[0].updatedAt
    store.expire(now: shown.addingTimeInterval(10), translating: false, running: true)
    XCTAssertTrue(store.lines[0].faded)
    Thread.sleep(forTimeInterval: 0.01)
    store.accept(.speaker(segment: 1, speaker: 1))
    XCTAssertEqual(store.lines[0].updatedAt, shown, "A label must not make a line live longer.")
    XCTAssertTrue(store.lines[0].faded)
  }

  func testMenuLineForWhatNameLearningKnows() {
    XCTAssertNil(SessionSnapshot.listeningTo(title: "", names: 0))
    XCTAssertEqual(SessionSnapshot.listeningTo(title: "", names: 1), "Learned 1 name")
    XCTAssertEqual(SessionSnapshot.listeningTo(title: "Frieren", names: 0), "Listening to: Frieren")
    XCTAssertEqual(
      SessionSnapshot.listeningTo(title: "Arsenal vs Chelsea", names: 28), "Listening to: Arsenal vs Chelsea · 28 names")
  }
}
