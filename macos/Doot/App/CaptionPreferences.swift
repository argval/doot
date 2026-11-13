import DootCore
import Foundation

/// Stores appearance and engine options. The Gemini key stays in the Keychain.
struct CaptionPreferences: Codable, Equatable {
  var sourceLanguage = "en"
  var targetLanguage = "de"
  var translateEnabled = false
  var showOriginalText = true
  var fontSize = 28.0
  var idleOpacity = 0.42
  var saveHistory = true
  /// "What's playing?": helps Gemini spell names. Empty means no hint.
  var contextHint = ""

  /// The engine keeps this many characters of the hint.
  static let contextHintLimit = 80

  init() {}

  /// Reads each key on its own. A missing key keeps its default and an unknown key is ignored,
  /// so preferences saved by an older build still load.
  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    sourceLanguage = try values.decodeIfPresent(String.self, forKey: .sourceLanguage) ?? sourceLanguage
    targetLanguage = try values.decodeIfPresent(String.self, forKey: .targetLanguage) ?? targetLanguage
    translateEnabled = try values.decodeIfPresent(Bool.self, forKey: .translateEnabled) ?? translateEnabled
    showOriginalText = try values.decodeIfPresent(Bool.self, forKey: .showOriginalText) ?? showOriginalText
    fontSize = try values.decodeIfPresent(Double.self, forKey: .fontSize) ?? fontSize
    idleOpacity = try values.decodeIfPresent(Double.self, forKey: .idleOpacity) ?? idleOpacity
    saveHistory = try values.decodeIfPresent(Bool.self, forKey: .saveHistory) ?? saveHistory
    contextHint = try values.decodeIfPresent(String.self, forKey: .contextHint) ?? contextHint
  }

  /// Clamps numbers and replaces a language that Gemini Live does not offer with a default.
  mutating func normalize() {
    fontSize = fontSize.isFinite ? min(40, max(18, fontSize.rounded())) : 28
    idleOpacity = idleOpacity.isFinite ? min(1, max(0, idleOpacity)) : 0.42
    sourceLanguage = sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    targetLanguage = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    if !CaptionLanguage.codes.contains(sourceLanguage) { sourceLanguage = "en" }
    if !CaptionLanguage.targetCodes.contains(targetLanguage) { targetLanguage = "de" }
    // Not trimmed here: this runs on every keystroke, and the engine trims the hint.
    if contextHint.count > Self.contextHintLimit { contextHint = String(contextHint.prefix(Self.contextHintLimit)) }
  }

  mutating func toggleTranslation() { translateEnabled.toggle() }

  /// Translation into the spoken language is only transcription; the engine uses Transcribe Live for it.
  var translates: Bool { translateEnabled && targetLanguage != sourceLanguage }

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
    value.normalize()
    return value
  }
}

/// Reuses the donor's searchable language labels, including native spellings.
struct CaptionLanguage: Identifiable, Sendable {
  let id: String
  var label: String {
    if id == "auto" { return "Auto detect" }
    return Locale(identifier: "en").localizedString(forIdentifier: id)?.capitalized ?? id
  }

  func matches(_ query: String) -> Bool {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if needle.isEmpty || label.localizedStandardContains(needle) || id.localizedStandardContains(needle) {
      return true
    }
    return Locale(identifier: id).localizedString(forLanguageCode: id)?.localizedStandardContains(needle) == true
  }

  /// Source choices without translation leave out languages Transcribe Live does not list.
  static func choices(allowingAuto: Bool, transcribing: Bool = false) -> [Self] {
    (allowingAuto ? codes : targetCodes)
      .filter { !transcribing || transcribeLiveSupports(language: $0) }
      .map { Self(id: $0) }
  }

  // Languages that Gemini Live accepts. Source and target use the same list.
  static let targetCodes = [
    "en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "ar", "ru", "nl", "pl", "tr", "vi",
    "th", "id", "af", "ak", "sq", "am", "hy", "az", "eu", "be", "bg", "my", "ca", "hr", "cs",
    "da", "et", "fil", "fi", "gl", "ka", "el", "ha", "he", "hu", "is", "jv", "kk", "km", "rw",
    "lo", "lv", "lt", "mk", "ms", "mn", "no", "fa", "ro", "sr", "si", "sk", "sl", "su", "sw",
    "sv", "uk", "uz", "zu", "hi", "bn", "gu", "kn", "ml", "mr", "pa", "ta", "te", "ur", "ne",
    "sd",
  ]
  /// The source list adds automatic detection.
  static let codes = ["auto"] + targetCodes
}
