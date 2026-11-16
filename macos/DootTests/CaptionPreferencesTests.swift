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
    XCTAssertEqual(value.glossaryText, "", "The donor's \"glossary\" key is not read as the names glossary.")
  }

  func testPreferencesSavedBeforeThisChangeKeepTheirValuesAndGetNewDefaults() throws {
    let old = """
      {"sourceLanguage":"fr","targetLanguage":"it","translateEnabled":true,"showOriginalText":true,
       "fontSize":30,"idleOpacity":0.6,"saveHistory":false,"contextHint":"Le Tour"}
      """
    let value = try JSONDecoder().decode(CaptionPreferences.self, from: Data(old.utf8))
    XCTAssertEqual(value.sourceLanguage, "fr")
    XCTAssertEqual(value.targetLanguage, "it")
    XCTAssertFalse(value.saveHistory)
    XCTAssertEqual(value.contextHint, "Le Tour")
    XCTAssertTrue(value.silenceGate)
    XCTAssertEqual(value.sessionLimitMinutes, 0)
    XCTAssertNil(value.costPerMinute, "Doot never fills in a price.")
    XCTAssertEqual(value.liveTranslateModel, "")
    XCTAssertEqual(value.transcribeModel, "")
    XCTAssertEqual(value.historyRetention, .forever)
    XCTAssertEqual(value.speechRoute, .gemini)
    XCTAssertFalse(value.soundCues)
    XCTAssertTrue(value.speakerColours, "Speaker colours are on for preferences saved before they existed.")
    XCTAssertTrue(value.learnNames, "Name learning is on for preferences saved before it existed.")
    XCTAssertTrue(value.lateCaptionNote, "The late note is on for preferences saved before it existed.")
    XCTAssertEqual(value.glossaryText, "")
    XCTAssertFalse(value.nameSearch, "Google Search costs extra, so it stays off for older preferences.")
  }

  func testGlossaryAndNameSearchRoundTripAndSplitIntoTerms() throws {
    var preferences = CaptionPreferences()
    preferences.glossaryText = "Kylian Mbappé, Vinícius Júnior\nJude Bellingham,,"
    preferences.nameSearch = true
    let back = try JSONDecoder().decode(CaptionPreferences.self, from: try JSONEncoder().encode(preferences))
    XCTAssertEqual(back.glossaryText, preferences.glossaryText)
    XCTAssertTrue(back.nameSearch)
    XCTAssertEqual(back.glossaryTerms, ["Kylian Mbappé", " Vinícius Júnior", "Jude Bellingham"], "The engine trims each term.")
    preferences.glossaryText = String(repeating: "x", count: 5_000)
    preferences.normalize()
    XCTAssertEqual(preferences.glossaryText.count, CaptionPreferences.glossaryTextLimit)
  }

  func testLateCaptionNoteIsOnByDefaultAndRoundTripsWhenOff() throws {
    var preferences = CaptionPreferences()
    XCTAssertTrue(preferences.lateCaptionNote)
    preferences.lateCaptionNote = false
    let back = try JSONDecoder().decode(CaptionPreferences.self, from: try JSONEncoder().encode(preferences))
    XCTAssertFalse(back.lateCaptionNote)
  }

  func testSpeakerColoursAreOnByDefaultAndRoundTripWhenOff() throws {
    var preferences = CaptionPreferences()
    XCTAssertTrue(preferences.speakerColours)
    preferences.speakerColours = false
    let back = try JSONDecoder().decode(CaptionPreferences.self, from: try JSONEncoder().encode(preferences))
    XCTAssertFalse(back.speakerColours)
  }

  func testSarvamRouteKeepsIndianLanguagesAndRepairsOthers() throws {
    var preferences = CaptionPreferences()
    preferences.speechRoute = .sarvam
    preferences.sourceLanguage = "or"
    preferences.targetLanguage = "kok"
    preferences.normalize()
    XCTAssertEqual(preferences.sourceLanguage, "or", "Odia is a Sarvam language, though Gemini does not list it.")
    XCTAssertEqual(preferences.targetLanguage, "kok")
    preferences.sourceLanguage = "fr"
    preferences.targetLanguage = "de"
    preferences.normalize()
    XCTAssertEqual(preferences.sourceLanguage, "hi")
    XCTAssertEqual(preferences.targetLanguage, "en")
    let back = try JSONDecoder().decode(CaptionPreferences.self, from: try JSONEncoder().encode(preferences))
    XCTAssertEqual(back.speechRoute, .sarvam)
  }

  func testSarvamChoicesOfferAutoAndOnlySupportedTargets() {
    let sources = CaptionLanguage.sarvamChoices(source: true, from: "hi").map(\.id)
    XCTAssertEqual(sources.first, "auto")
    XCTAssertTrue(sources.contains("ta") && !sources.contains("fr"))
    let targets = CaptionLanguage.sarvamChoices(source: false, from: "hi").map(\.id)
    XCTAssertTrue(targets.contains("en") && targets.contains("ta"))
    XCTAssertFalse(targets.contains("auto"))
  }

  func testAppleRouteAndCuesRoundTripWithoutReplacingAuto() throws {
    var preferences = CaptionPreferences()
    preferences.speechRoute = .apple
    preferences.soundCues = true
    preferences.sourceLanguage = "auto"
    preferences.normalize()
    let saved = try JSONEncoder().encode(preferences)
    let back = try JSONDecoder().decode(CaptionPreferences.self, from: saved)
    XCTAssertEqual(back, preferences)
    XCTAssertEqual(back.sourceLanguage, "auto", "Setup must ask for a language instead of silently choosing one.")
    preferences.sourceLanguage = "nb"
    preferences.normalize()
    XCTAssertEqual(preferences.sourceLanguage, "nb", "Apple languages must not be limited to Gemini's list.")
    let future = try JSONDecoder().decode(CaptionPreferences.self, from: Data(#"{"speechRoute":"future","fontSize":31}"#.utf8))
    XCTAssertEqual(future.speechRoute, .gemini)
    XCTAssertEqual(future.fontSize, 31)
  }

  func testNewPreferencesRoundTripAndBadValuesAreRepaired() throws {
    var value = CaptionPreferences()
    value.silenceGate = false
    value.sessionLimitMinutes = 60
    value.costPerMinute = 0.5
    value.historyRetention = .month
    let back = try JSONDecoder().decode(CaptionPreferences.self, from: JSONEncoder().encode(value))
    XCTAssertEqual(back, value)
    value.sessionLimitMinutes = 45
    value.costPerMinute = -1
    value.normalize()
    XCTAssertEqual(value.sessionLimitMinutes, 0)
    XCTAssertNil(value.costPerMinute)
    let future = #"{"fontSize":31,"historyRetention":365}"#
    let kept = try JSONDecoder().decode(CaptionPreferences.self, from: Data(future.utf8))
    XCTAssertEqual(kept.fontSize, 31, "An unknown retention value must not drop other settings.")
    XCTAssertEqual(kept.historyRetention, .forever)
  }

  func testRetentionMapsToDaysAndOnlyAShorterPeriodNeedsConfirmation() {
    XCTAssertEqual(HistoryRetention.allCases.map(\.rawValue), [0, 7, 30, 90])
    XCTAssertTrue(HistoryRetention.week.needsConfirmation(replacing: .forever))
    XCTAssertTrue(HistoryRetention.week.needsConfirmation(replacing: .month))
    XCTAssertFalse(HistoryRetention.quarter.needsConfirmation(replacing: .week), "A longer period deletes nothing.")
    XCTAssertFalse(HistoryRetention.forever.needsConfirmation(replacing: .week))
    XCTAssertFalse(HistoryRetention.week.needsConfirmation(replacing: .week))
  }

  func testModelFieldFollowsTheModeAndIsTrimmedAndCapped() {
    var value = CaptionPreferences()
    value.liveTranslateModel = "translate-x"
    value.transcribeModel = " transcribe-y "
    XCTAssertEqual(value.activeModel, "transcribe-y".trimmingCharacters(in: .whitespaces), "Translation is off.")
    value.translateEnabled = true
    value.sourceLanguage = "es"
    value.targetLanguage = "en"
    XCTAssertEqual(value.activeModel, "translate-x")
    value.liveTranslateModel = "  "
    XCTAssertNil(value.activeModel, "A blank field means the default model.")
    value.transcribeModel = String(repeating: "m", count: 150)
    value.normalize()
    XCTAssertEqual(value.transcribeModel.count, CaptionPreferences.modelNameLimit)
    value.translateEnabled = false
    XCTAssertEqual(value.activeModel?.count, CaptionPreferences.modelNameLimit)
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
