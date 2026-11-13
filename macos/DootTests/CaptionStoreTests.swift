import DootCore
import XCTest

@testable import Doot

final class CaptionStoreTests: XCTestCase {
  func testCueDoesNotFinishOrReplaceTheOpenSpeechCaption() {
    for translating in [false, true] {
      var store = CaptionStore()
      store.accept(.sourcePartial(segment: 1, text: "speaking"))
      store.accept(.sourceFinal(segment: 2, text: translating ? "" : "[applause]"))
      if translating {
        store.accept(.translation(segment: 2, committed: "[applause]", tentative: "", status: .final, revision: 1))
      }
      store.accept(.sourcePartial(segment: 1, text: "speaking continues"))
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
    store.accept(.sourcePartial(segment: 1, text: "hello"))
    store.accept(.sourceFinal(segment: 1, text: ""))
    XCTAssertEqual(store.lines.first?.sourceText, "hello")
    XCTAssertEqual(store.lines.first?.sourceFinal, true)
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
}
