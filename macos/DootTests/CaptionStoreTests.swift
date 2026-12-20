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

  func testSpeakerLayoutReplacesFinalizedRowAtomicallyWithDistinctRowIDsAndParentSegmentID() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: "Hola. ¿Todo bien?"))
    store.accept(.translation(segment: 1, committed: "Hello. All good?", tentative: "", status: .final, revision: 2))

    let accepted = store.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "Hola.", text: "Hello.", startMs: 0, endMs: 800, speaker: 1, overlapping: false),
      HistorySegment(source: "¿Todo bien?", text: "All good?", startMs: 800, endMs: 1_600, speaker: 8, overlapping: false),
    ]))
    XCTAssertTrue(accepted)
    XCTAssertEqual(store.lines.map(\.id), [1, 1], "Split rows keep the parent segment ID for timing.")
    XCTAssertEqual(Set(store.lines.map(\.rowID)).count, 2, "Split rows have distinct SwiftUI identities.")
    XCTAssertEqual(store.lines.map(\.sourceText), ["Hola.", "¿Todo bien?"])
    XCTAssertEqual(store.lines.map(\.text), ["Hello.", "All good?"])
    XCTAssertEqual(store.lines.map(\.speaker), [1, 8])
    XCTAssertEqual(store.lines.map(\.speakerIdentity), [.confirmed(1), .confirmed(8)])
    XCTAssertTrue(store.lines.allSatisfy { !$0.isLive && $0.translationFinal && $0.isLaidOut })
  }

  func testSpeakerLayoutPreservesArrivalOrderCapsToThreeRowsAndKeepsUpdatedAtAndFade() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: "First"))
    store.accept(.sourceFinal(segment: 2, text: "Second A. Second B."))
    let secondShown = store.lines[1].updatedAt
    store.expire(now: secondShown.addingTimeInterval(10), translating: false, running: true)
    XCTAssertTrue(store.lines[1].faded)
    store.accept(.sourceFinal(segment: 3, text: "Third"))

    Thread.sleep(forTimeInterval: 0.01)
    XCTAssertTrue(store.accept(.speakerLayout(segment: 2, parts: [
      HistorySegment(source: "", text: "Second A.", startMs: 1_000, endMs: 1_500, speaker: 2, overlapping: false),
      HistorySegment(source: "", text: "Second B.", startMs: 1_500, endMs: 2_000, speaker: 4, overlapping: false),
    ])))
    XCTAssertEqual(store.lines.map(\.id), [2, 2, 3], "Segment 1 is evicted to keep the last 3 rows in arrival order.")
    XCTAssertEqual(store.lines.map(\.text), ["Second A.", "Second B.", "Third"])
    XCTAssertEqual(store.lines[0].updatedAt, secondShown)
    XCTAssertEqual(store.lines[1].updatedAt, secondShown)
    XCTAssertTrue(store.lines[0].faded)
    XCTAssertTrue(store.lines[1].faded)
    XCTAssertFalse(store.lines[2].faded)
  }

  func testSpeakerLayoutHandlesUntranslatedUnavailableAndTranslationOnlyParts() {
    // 1. Transcription-only (source empty, text is transcript).
    var transcriptStore = CaptionStore()
    transcriptStore.accept(.sourceFinal(segment: 1, text: "One. Two."))
    XCTAssertTrue(transcriptStore.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "", text: "One.", startMs: 0, endMs: 500, speaker: 1, overlapping: false),
      HistorySegment(source: "", text: "Two.", startMs: 500, endMs: 1_000, speaker: 2, overlapping: false),
    ])))
    XCTAssertEqual(transcriptStore.lines.map(\.text), ["One.", "Two."])
    XCTAssertEqual(transcriptStore.lines.map(\.sourceText), ["One.", "Two."])
    XCTAssertTrue(transcriptStore.lines.allSatisfy { !$0.hasTranslation && $0.isSettled(translating: false, running: true) })

    // 2. Translation unavailable (source present, text empty) settles on normal 10 s / 11 s timer.
    var unavailableStore = CaptionStore()
    unavailableStore.accept(.sourceFinal(segment: 1, text: "Uno. Dos."))
    unavailableStore.accept(.translation(segment: 1, committed: "", tentative: "", status: .unavailable, revision: 1))
    XCTAssertTrue(unavailableStore.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "Uno.", text: "", startMs: 0, endMs: 500, speaker: 3, overlapping: false),
      HistorySegment(source: "Dos.", text: "", startMs: 500, endMs: 1_000, speaker: 4, overlapping: false),
    ])))
    XCTAssertEqual(unavailableStore.lines.map(\.text), ["Uno.", "Dos."])
    XCTAssertTrue(unavailableStore.lines.allSatisfy { !$0.hasTranslation && $0.isSettled(translating: true, running: true) })
    let shown = unavailableStore.lines[0].updatedAt
    unavailableStore.expire(now: shown.addingTimeInterval(10), translating: true, running: true)
    XCTAssertTrue(unavailableStore.lines.allSatisfy(\.faded))
    unavailableStore.expire(now: shown.addingTimeInterval(11), translating: true, running: true)
    XCTAssertTrue(unavailableStore.lines.isEmpty)

    // 3. Translation without transcript (source empty, parent had final translation).
    var translationOnlyStore = CaptionStore()
    translationOnlyStore.accept(.sourceFinal(segment: 1, text: ""))
    translationOnlyStore.accept(.translation(segment: 1, committed: "One. Two.", tentative: "", status: .final, revision: 1))
    XCTAssertTrue(translationOnlyStore.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "", text: "One.", startMs: 0, endMs: 500, speaker: 5, overlapping: false),
      HistorySegment(source: "", text: "Two.", startMs: 500, endMs: 1_000, speaker: 6, overlapping: false),
    ])))
    XCTAssertEqual(translationOnlyStore.lines.map(\.text), ["One.", "Two."])
    XCTAssertEqual(translationOnlyStore.lines.map(\.sourceText), ["", ""])
    XCTAssertTrue(translationOnlyStore.lines.allSatisfy { $0.translationFinal && $0.isSettled(translating: true, running: true) })
  }

  func testSpeakerLayoutMarksOverlappingOrUncertainAndNeverReopens() {
    var store = CaptionStore()
    store.accept(.sourceFinal(segment: 1, text: "Wait no—"))
    XCTAssertTrue(store.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "", text: "Wait no—", startMs: 0, endMs: 900, speaker: 2, overlapping: true),
    ])))
    XCTAssertEqual(store.lines[0].speakerIdentity, .overlapping)
    XCTAssertNil(store.lines[0].speaker, "Overlapping rows never also claim a confirmed single speaker.")
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "", text: "Wait no—", startMs: 0, endMs: 900, speaker: 1, overlapping: false),
    ])), "Laid-out rows must never re-open.")
    XCTAssertFalse(store.accept(.speaker(segment: 1, speaker: 1)))
    XCTAssertFalse(store.accept(.translation(segment: 1, committed: "Late", tentative: "", status: .final, revision: 1)))

    // Uncertain single row seals the layout too and suppresses duplicates after partial eviction.
    store.accept(.sourceFinal(segment: 2, text: "Uncertain"))
    XCTAssertTrue(store.accept(.speakerLayout(segment: 2, parts: [
      HistorySegment(source: "", text: "Uncertain", startMs: 1_000, endMs: 1_500, speaker: nil, overlapping: false),
    ])))
    XCTAssertEqual(store.lines[1].speakerIdentity, .unknown)
    XCTAssertTrue(store.lines[1].isLaidOut)
    XCTAssertFalse(store.accept(.speakerLayout(segment: 2, parts: [
      HistorySegment(source: "", text: "Uncertain", startMs: 1_000, endMs: 1_500, speaker: 3, overlapping: false),
    ])))

    // Split segment 3, partially evict part 0, then verify duplicate layout for segment 3 is rejected.
    store.accept(.sourceFinal(segment: 3, text: "A. B."))
    XCTAssertTrue(store.accept(.speakerLayout(segment: 3, parts: [
      HistorySegment(source: "", text: "A.", startMs: 2_000, endMs: 2_400, speaker: 1, overlapping: false),
      HistorySegment(source: "", text: "B.", startMs: 2_400, endMs: 2_800, speaker: 2, overlapping: false),
    ])))
    store.accept(.sourceFinal(segment: 4, text: "C."))
    store.accept(.sourceFinal(segment: 5, text: "D."))
    XCTAssertEqual(store.lines.map(\.id), [3, 4, 5], "Part 0 of segment 3 is evicted while part 1 remains.")
    XCTAssertFalse(store.accept(.speakerLayout(segment: 3, parts: [
      HistorySegment(source: "", text: "A.", startMs: 2_000, endMs: 2_400, speaker: 1, overlapping: false),
    ])), "Partially evicted laid-out segment must not re-open.")
  }

  func testSpeakerLayoutRejectsLiveUnknownEvictedEmptyAndAlreadyLabeledRows() {
    var store = CaptionStore()
    let sample = [HistorySegment(source: "", text: "Hi", startMs: 0, endMs: 500, speaker: 1, overlapping: false)]

    // Unknown segment before any caption must not create a line or advance newestSegment.
    XCTAssertFalse(store.accept(.speakerLayout(segment: 5, parts: sample)))
    XCTAssertTrue(store.lines.isEmpty)

    // Live source or tentative translation is rejected.
    XCTAssertTrue(store.accept(.sourcePartial(segment: 1, committed: "Hi", tentative: " there")))
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: sample)))
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "", tentative: "Hallo", status: .tentative, revision: 1)))
    XCTAssertTrue(store.accept(.sourceFinal(segment: 1, text: "Hi there")))
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: sample)), "Tentative translation is still live.")

    // Empty parts or blank parts are rejected without deleting the shown row.
    XCTAssertTrue(store.accept(.translation(segment: 1, committed: "Hallo dort", tentative: "", status: .final, revision: 2)))
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: [])))
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: [
      HistorySegment(source: "", text: "", startMs: 0, endMs: 500, speaker: 1, overlapping: false),
    ])))
    XCTAssertEqual(store.lines.map(\.text), ["Hallo dort"])

    // Speaker 0 is invalid; already-confirmed speaker rejects subsequent layout.
    XCTAssertFalse(store.accept(.speaker(segment: 1, speaker: 0)))
    XCTAssertTrue(store.accept(.speaker(segment: 1, speaker: 2)))
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: sample)))

    // Evicted segment is rejected.
    for id in UInt64(2)...4 { store.accept(.sourceFinal(segment: id, text: "Line \(id)")) }
    XCTAssertEqual(store.lines.map(\.id), [2, 3, 4])
    XCTAssertFalse(store.accept(.speakerLayout(segment: 1, parts: sample)))
  }

  func testMenuLineForWhatNameLearningKnows() {
    XCTAssertNil(SessionSnapshot.listeningTo(title: "", names: 0))
    XCTAssertEqual(SessionSnapshot.listeningTo(title: "", names: 1), "Learned 1 name")
    XCTAssertEqual(SessionSnapshot.listeningTo(title: "Frieren", names: 0), "Listening to: Frieren")
    XCTAssertEqual(
      SessionSnapshot.listeningTo(title: "Arsenal vs Chelsea", names: 28), "Listening to: Arsenal vs Chelsea · 28 names")
  }
}
