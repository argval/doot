import XCTest

@testable import Doot

final class CaptionPreferencesTests: XCTestCase {
  func testPreferencesFromAnOlderBuildStillLoad() throws {
    let old = """
      {"sourceLanguage":"es","targetLanguage":"fr","translateEnabled":true,"showOriginalText":false,
       "fontSize":32,"idleOpacity":0.5,"asrModel":"nova-3","llmBaseURL":"https://x.test",
       "tentativeModel":"a","finalModel":"b","reasoningEffort":"low","translatePartials":true,
       "glossary":"term","maxSegmentMs":8000}
      """
    let value = try JSONDecoder().decode(CaptionPreferences.self, from: Data(old.utf8))
    XCTAssertEqual(value.sourceLanguage, "es")
    XCTAssertEqual(value.targetLanguage, "fr")
    XCTAssertTrue(value.translateEnabled)
    XCTAssertFalse(value.showOriginalText)
    XCTAssertEqual(value.fontSize, 32)
    XCTAssertEqual(value.idleOpacity, 0.5)
    XCTAssertTrue(value.saveHistory, "A key that the old build never wrote keeps its default.")
    XCTAssertEqual(value.contextHint, "")
  }

  func testTranslatingIntoTheSpokenLanguageOnlyTranscribes() {
    var value = CaptionPreferences()
    value.translateEnabled = true
    value.sourceLanguage = "en"
    value.targetLanguage = "en"
    XCTAssertFalse(value.translates)
    value.sourceLanguage = "auto"
    XCTAssertTrue(value.translates, "Auto detect may hear another language.")
  }

  func testContextHintKeepsSpacesWhileTypingButIsCapped() {
    var value = CaptionPreferences()
    value.contextHint = "El Clásico "
    value.normalize()
    XCTAssertEqual(value.contextHint, "El Clásico ", "A space typed between words must survive.")
    value.contextHint = String(repeating: "x", count: 200)
    value.normalize()
    XCTAssertEqual(value.contextHint.count, CaptionPreferences.contextHintLimit)
  }

  func testEmptyObjectGivesDefaults() throws {
    let value = try JSONDecoder().decode(CaptionPreferences.self, from: Data("{}".utf8))
    XCTAssertEqual(value, CaptionPreferences())
  }

  func testUnknownLanguagesFallBackToDefaults() {
    var value = CaptionPreferences()
    value.sourceLanguage = "zh-HK"
    value.targetLanguage = "od"
    value.normalize()
    XCTAssertEqual(value.sourceLanguage, "en")
    XCTAssertEqual(value.targetLanguage, "de")
    value.targetLanguage = "auto"
    value.normalize()
    XCTAssertEqual(value.targetLanguage, "de", "Auto detect is only a source choice.")
  }

  func testListedLanguagesSurviveNormalize() {
    var value = CaptionPreferences()
    value.sourceLanguage = "auto"
    value.targetLanguage = "fil"
    value.normalize()
    XCTAssertEqual(value.sourceLanguage, "auto")
    XCTAssertEqual(value.targetLanguage, "fil")
  }

  func testLanguageListsHaveNoDuplicatesAndOnlySourceOffersAuto() {
    XCTAssertEqual(Set(CaptionLanguage.codes).count, CaptionLanguage.codes.count)
    XCTAssertFalse(CaptionLanguage.targetCodes.contains("auto"))
    XCTAssertEqual(CaptionLanguage.choices(allowingAuto: true).first?.label, "Auto detect")
    XCTAssertEqual(CaptionLanguage.choices(allowingAuto: false).map(\.id), CaptionLanguage.targetCodes)
  }

  func testTranscriptionOffersOnlyLanguagesTranscribeLiveLists() {
    let ids = CaptionLanguage.choices(allowingAuto: true, transcribing: true).map(\.id)
    XCTAssertTrue(ids.contains("auto") && ids.contains("en") && ids.contains("hi"))
    XCTAssertFalse(ids.contains("ak") || ids.contains("eu"), "Transcribe Live does not list these.")
    XCTAssertTrue(CaptionLanguage.choices(allowingAuto: true).map(\.id).contains("ak"), "Translation still offers them.")
  }
}
