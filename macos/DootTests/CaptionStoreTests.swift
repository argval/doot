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

  func testTentativeTranslationAllowsCompleteReplacementWhenPrefixChangesAndRejectsStaleRevisions() {
    var store = CaptionStore()
    store.accept(.sourcePartial(segment: 1, committed: "He", tentative: " shoots"))
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "He shoots", tentative: " the ball", status: .tentative, revision: 1)))
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "She passes the ball", status: .tentative, revision: 2)))
    XCTAssertEqual(store.lines[0].committed, "")
    XCTAssertEqual(store.lines[0].tentative, "She passes the ball")
    XCTAssertEqual(store.lines[0].text, "She passes the ball")
    XCTAssertTrue(store.lines[0].isLive)

    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "Actually a goal", status: .tentative, revision: 3)))
    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "", tentative: "Stale draft", status: .tentative, revision: 3)),
                   "Equal revision must be rejected.")
    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "", tentative: "Older draft", status: .tentative, revision: 2)),
                   "Lower revision must be rejected.")
    XCTAssertEqual(store.lines[0].text, "Actually a goal")

    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "Final goal", tentative: "", status: .final, revision: 4)))
    XCTAssertEqual(store.lines[0].committed, "Final goal")
    XCTAssertEqual(store.lines[0].tentative, "")
    XCTAssertTrue(store.lines[0].translationFinal)
    XCTAssertFalse(store.lines[0].isLive)
  }

  func testUnavailableTranslationClearsStaleDraftAndSettlesAsOriginalWithNormalExpiration() {
    var store = CaptionStore()
    store.accept(.sourcePartial(segment: 1, committed: "Hello", tentative: " world"))
    store.accept(.translation(segment: 1, committed: "", tentative: "Hallo Welt", status: .tentative, revision: 1))
    store.accept(.sourceFinal(segment: 1, text: "Hello world"))
    XCTAssertEqual(store.lines[0].text, "Hallo Welt")
    XCTAssertTrue(store.lines[0].isLive)

    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 1)),
                   "Stale unavailable revision must be rejected.")
    XCTAssertEqual(store.lines[0].text, "Hallo Welt")

    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 2)))
    XCTAssertFalse(store.lines[0].hasTranslation)
    XCTAssertEqual(store.lines[0].committed, "")
    XCTAssertEqual(store.lines[0].tentative, "")
    XCTAssertFalse(store.lines[0].translationFinal)
    XCTAssertEqual(store.lines[0].text, "Hello world")
    XCTAssertFalse(store.lines[0].isLive)

    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "Late", tentative: "", status: .final, revision: 3)),
                   "Settled unavailable translation must not accept further translations.")
    XCTAssertFalse(store.accept(.sourceFinal(segment: 1, text: "Other")))
    XCTAssertTrue(store.accept(.speaker(segment: 1, speaker: 2)),
                  "Speaker labels still apply to a line settled as original.")

    let settledAt = store.lines[0].updatedAt
    store.expire(now: settledAt.addingTimeInterval(10), translating: true, running: true)
    XCTAssertTrue(store.lines[0].faded, "Unavailable translation expires on the normal 10 s settled timer.")
    store.expire(now: settledAt.addingTimeInterval(11), translating: true, running: true)
    XCTAssertTrue(store.lines.isEmpty, "Unavailable translation removes on the normal 11 s settled timer.")
  }

  func testUnavailableWithoutPriorDraftSettlesOriginalForNormalExpiration() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: "Original only"))
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 1)))
    XCTAssertEqual(store.lines[0].text, "Original only")
    XCTAssertFalse(store.lines[0].hasTranslation)
    XCTAssertFalse(store.lines[0].isLive)

    let settledAt = store.lines[0].updatedAt
    store.expire(now: settledAt.addingTimeInterval(10), translating: true, running: true)
    XCTAssertTrue(store.lines[0].faded)
    store.expire(now: settledAt.addingTimeInterval(11), translating: true, running: true)
    XCTAssertTrue(store.lines.isEmpty)
  }

  func testUnavailableDoesNotCreateBlankLineOrResurrectEvictedOrExpiredSegments() {
    var store = CaptionStore()
    XCTAssertFalse(store.accept(.sourceFinal(segment: 1, text: "")))
    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 1)))
    XCTAssertTrue(store.lines.isEmpty)

    // Draft-only line with no source text is removed when unavailable and never resurrected.
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "Draft only", status: .tentative, revision: 1)))
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 2)))
    XCTAssertTrue(store.lines.isEmpty)
    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "Late", tentative: "", status: .final, revision: 3)))
    XCTAssertTrue(store.lines.isEmpty)

    // Evicted segments must not reappear on unavailable or late translation events.
    for id in UInt64(2)...5 {
      store.accept(.sourcePartial(segment: id, committed: "line \(id)", tentative: ""))
    }
    XCTAssertEqual(store.lines.map(\.id), [3, 4, 5], "Segment 2 is evicted.")
    XCTAssertFalse(store.accept(.translation(segment: 2, committed: "", tentative: "", status: .unavailable, revision: 1)))
    XCTAssertFalse(store.accept(.translation(segment: 2, committed: "Late", tentative: "", status: .final, revision: 2)))
    XCTAssertEqual(store.lines.map(\.id), [3, 4, 5])

    // Expired segments must not reappear either.
    let expiredAt = store.lines[2].updatedAt.addingTimeInterval(31)
    store.expire(now: expiredAt, translating: true, running: true)
    XCTAssertTrue(store.lines.isEmpty)
    XCTAssertFalse(store.accept(.translation(segment: 5, committed: "", tentative: "", status: .unavailable, revision: 1)))
    XCTAssertFalse(store.accept(.translation(segment: 5, committed: "Late", tentative: "", status: .final, revision: 2)))
    XCTAssertTrue(store.lines.isEmpty)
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
