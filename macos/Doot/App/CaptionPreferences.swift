import Foundation

/// Stores appearance and engine options. Provider keys stay in the existing Keychain service.
struct CaptionPreferences: Codable, Equatable {
  var sourceLanguage = "en"
  var targetLanguage = "de"
  var translateEnabled = false
  var showOriginalText = true
  var fontSize = 28.0
  var idleOpacity = 0.42
  var asrModel = "nova-3"
  var llmBaseURL = "https://api.openai.com/v1"
  var tentativeModel = ""
  var finalModel = ""
  var reasoningEffort = "low"
  var translatePartials = true
  var glossary = ""
  var maxSegmentMs: UInt32 = 8_000

  mutating func normalize() {
    fontSize = fontSize.isFinite ? min(40, max(18, fontSize.rounded())) : 28
    idleOpacity = idleOpacity.isFinite ? min(1, max(0, idleOpacity)) : 0.42
    maxSegmentMs = min(60_000, max(1_000, maxSegmentMs))
    sourceLanguage = sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    targetLanguage = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    if sourceLanguage.isEmpty { sourceLanguage = "en" }
    if targetLanguage.isEmpty || targetLanguage == "auto" { targetLanguage = "de" }
  }

  mutating func toggleTranslation() { translateEnabled.toggle() }

  static func load() -> Self {
    let defaults = UserDefaults.standard
    if let data = defaults.data(forKey: "phase4.preferences"),
      var value = try? JSONDecoder().decode(Self.self, from: data) {
      value.normalize()
      return value
    }
    // Keep the configuration entered in the Phase 3 window.
    var value = Self()
    value.sourceLanguage = defaults.string(forKey: "sourceLanguage") ?? value.sourceLanguage
    let target = defaults.string(forKey: "targetLanguage") ?? ""
    value.translateEnabled = !target.isEmpty
    value.targetLanguage = target.isEmpty ? value.targetLanguage : target
    value.asrModel = defaults.string(forKey: "asrModel") ?? value.asrModel
    value.llmBaseURL = defaults.string(forKey: "llmBaseURL") ?? value.llmBaseURL
    value.tentativeModel = defaults.string(forKey: "tentativeModel") ?? ""
    value.finalModel = defaults.string(forKey: "finalModel") ?? ""
    value.reasoningEffort = defaults.string(forKey: "reasoningEffort") ?? value.reasoningEffort
    if defaults.object(forKey: "translatePartials") != nil {
      value.translatePartials = defaults.bool(forKey: "translatePartials")
    }
    value.normalize()
    return value
  }
}

/// Reuses the donor's searchable language labels, including native spellings.
struct CaptionLanguage: Identifiable, Sendable {
  let id: String
  var label: String {
    if id == "auto" { return "Multilingual" }
    if id == "od" { return "Odia" }
    return Locale(identifier: "en").localizedString(forIdentifier: id)?.capitalized ?? id
  }

  func matches(_ query: String) -> Bool {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if needle.isEmpty || label.localizedStandardContains(needle) || id.localizedStandardContains(needle) {
      return true
    }
    return Locale(identifier: id).localizedString(forLanguageCode: id)?.localizedStandardContains(needle) == true
  }

  static func choices(allowingAuto: Bool) -> [Self] {
    (allowingAuto ? codes : codes.filter { $0 != "auto" }).map { Self(id: $0) }
  }

  // Nova-3 base languages, checked against Deepgram's model/language documentation.
  static let sourceCodes = [
    "auto", "en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "zh-HK", "ar", "ru",
    "nl", "pl", "tr", "vi", "th", "id", "af", "hy", "as", "be", "bn", "bs", "bg", "ca",
    "hr", "cs", "da", "et", "fi", "ka", "el", "gu", "he", "hi", "hu", "kn", "kk", "lv",
    "lt", "mk", "ms", "mr", "mn", "ne", "no", "ps", "fa", "pa", "ro", "sr", "sk", "sl",
    "sv", "tl", "ta", "te", "uk", "ur",
  ]
  static let codes = sourceCodes + [
    "ml", "od", "sw", "is", "ga", "cy", "zu", "ak", "sq", "am", "az", "eu", "my", "fil",
    "gl", "ha", "jv", "km", "rw", "lo", "si", "su", "uz", "kok", "ks", "sd", "sa", "sat",
    "mni", "brx", "mai", "doi",
  ]
}
