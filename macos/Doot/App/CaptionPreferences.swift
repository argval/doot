import DootCore
import Foundation

/// Stores appearance and engine options. Service keys stay in the Keychain.
struct CaptionPreferences: Codable, Equatable {
  var sourceLanguage = "en"
  var targetLanguage = "de"
  var translateEnabled = false
  var showOriginalText = true
  var fontSize = 28.0
  var idleOpacity = 0.42
  var saveHistory = true
  /// "What's playing?": helps the cloud service spell names. Empty means no hint.
  var contextHint = ""
  /// Stop sending audio during silence. The service bills the audio that is sent.
  var silenceGate = true
  /// Pause a capture after this many minutes of sent audio. 0 is Off.
  var sessionLimitMinutes = 0
  /// What the user pays per minute, in their own currency. `nil` shows no cost estimate.
  var costPerMinute: Double?
  /// Optional model names. Empty means the default model.
  var liveTranslateModel = ""
  var transcribeModel = ""
  var historyRetention = HistoryRetention.forever
  /// Which service makes the captions. Apple runs on this Mac and needs macOS 26.
  var speechRoute = SpeechRoute.gemini
  /// Caption applause, laughter, and music. Experimental, so off by default.
  var soundCues = false
  /// Colour finished captions by speaker. It works once the speaker model is downloaded in Settings.
  var speakerColours = true
  /// Show a note on the overlay when live captions run about 3 s or more behind the sound.
  var lateCaptionNote = true
  /// Let Gemini read recent captions to learn the show and fix name spellings. Needs a Gemini key.
  var learnNames = true
  /// Names and terms the user knows are spelled right, one per line or separated by commas.
  /// Kept as typed; the engine cleans the terms. Empty means none.
  var glossaryText = ""
  /// Let name learning look names up with Google Search. Google bills each search, so it is off by default.
  var nameSearch = false
  /// Where live captions get their audio. File and link imports ignore it.
  var audioSource = AudioSource.systemAudio

  /// The engine keeps this many characters of the hint.
  static let contextHintLimit = 80
  /// The engine rejects a longer model name.
  static let modelNameLimit = 100
  /// The engine keeps 50 terms and rejects more than 10,000 characters, so longer text is cut.
  static let glossaryTextLimit = 3_000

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
    silenceGate = try values.decodeIfPresent(Bool.self, forKey: .silenceGate) ?? silenceGate
    sessionLimitMinutes = try values.decodeIfPresent(Int.self, forKey: .sessionLimitMinutes) ?? sessionLimitMinutes
    costPerMinute = try values.decodeIfPresent(Double.self, forKey: .costPerMinute)
    liveTranslateModel = try values.decodeIfPresent(String.self, forKey: .liveTranslateModel) ?? liveTranslateModel
    transcribeModel = try values.decodeIfPresent(String.self, forKey: .transcribeModel) ?? transcribeModel
    // A retention value from a newer build must not drop the other settings.
    historyRetention = (try? values.decodeIfPresent(HistoryRetention.self, forKey: .historyRetention)) ?? historyRetention
    speechRoute = (try? values.decodeIfPresent(SpeechRoute.self, forKey: .speechRoute)) ?? speechRoute
    soundCues = try values.decodeIfPresent(Bool.self, forKey: .soundCues) ?? soundCues
    learnNames = try values.decodeIfPresent(Bool.self, forKey: .learnNames) ?? learnNames
    glossaryText = try values.decodeIfPresent(String.self, forKey: .glossaryText) ?? glossaryText
    nameSearch = try values.decodeIfPresent(Bool.self, forKey: .nameSearch) ?? nameSearch
    speakerColours = try values.decodeIfPresent(Bool.self, forKey: .speakerColours) ?? speakerColours
    lateCaptionNote = try values.decodeIfPresent(Bool.self, forKey: .lateCaptionNote) ?? lateCaptionNote
    // A source from a newer build must not drop the other settings.
    audioSource = (try? values.decodeIfPresent(AudioSource.self, forKey: .audioSource)) ?? audioSource
  }

  /// Clamps numbers and replaces a language that the cloud route does not offer with a default.
  mutating func normalize() {
    fontSize = fontSize.isFinite ? min(40, max(18, fontSize.rounded())) : 28
    idleOpacity = idleOpacity.isFinite ? min(1, max(0, idleOpacity)) : 0.42
    sourceLanguage = sourceLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    targetLanguage = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    switch speechRoute {
    case .gemini:
      if !CaptionLanguage.codes.contains(sourceLanguage) { sourceLanguage = "en" }
      if !CaptionLanguage.targetCodes.contains(targetLanguage) { targetLanguage = "de" }
    case .sarvam:
      if !CaptionLanguage.sarvamCodes.contains(sourceLanguage) { sourceLanguage = "hi" }
      if !CaptionLanguage.sarvamTargetCodes.contains(targetLanguage) { targetLanguage = "en" }
    case .openai:
      if !CaptionLanguage.codes.contains(sourceLanguage) { sourceLanguage = "en" }
      if !CaptionLanguage.targetCodes.contains(targetLanguage) { targetLanguage = "de" }
    case .apple:
      break
    }
    // Not trimmed here: this runs on every keystroke, and the engine trims the hint.
    if contextHint.count > Self.contextHintLimit { contextHint = String(contextHint.prefix(Self.contextHintLimit)) }
    if glossaryText.count > Self.glossaryTextLimit { glossaryText = String(glossaryText.prefix(Self.glossaryTextLimit)) }
    if !SessionLimit.choices.contains(sessionLimitMinutes) { sessionLimitMinutes = 0 }
    if let cost = costPerMinute, !(cost.isFinite && cost >= 0) { costPerMinute = nil }
    liveTranslateModel = Self.cleanModelName(liveTranslateModel)
    transcribeModel = Self.cleanModelName(transcribeModel)
    if case .app(let bundleID, let name) = audioSource {
      audioSource = bundleID.isEmpty ? .systemAudio : .app(bundleID: bundleID, name: name.isEmpty ? bundleID : name)
    }
  }

  /// Model names hold no spaces, so trimming on each keystroke is safe. Cuts to the engine limit.
  private static func cleanModelName(_ name: String) -> String {
    String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(modelNameLimit))
  }

  /// The model name for the mode that the next capture uses, trimmed. `nil` means the default.
  var activeModel: String? {
    let name = (translates ? liveTranslateModel : transcribeModel).trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
  }

  /// The glossary split at commas and line breaks. The engine trims the terms and drops empty and repeated ones.
  var glossaryTerms: [String] {
    glossaryText.split(whereSeparator: { $0 == "," || $0.isNewline }).map(String.init)
  }

  mutating func toggleTranslation() { translateEnabled.toggle() }

  /// Translation into the spoken language is only transcription; the engine uses Transcribe Live for it.
  var translates: Bool { translateEnabled && targetLanguage != sourceLanguage }

  static func load(from defaults: UserDefaults = .standard) -> Self {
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

/// The service that turns captured audio into captions. The raw value is stored in preferences.
enum SpeechRoute: String, Codable, CaseIterable {
  case gemini, apple, sarvam, openai

  var label: String {
    switch self {
    case .gemini: return "Gemini Live"
    case .sarvam: return "Sarvam · Indian languages"
    case .openai: return "OpenAI Realtime"
    case .apple: return "Apple · On-device · Experimental"
    }
  }

  /// The cloud service's name in messages. Apple has none.
  var serviceName: String? {
    switch self {
    case .gemini: return "Gemini"
    case .sarvam: return "Sarvam"
    case .openai: return "OpenAI"
    case .apple: return nil
    }
  }

  /// Cloud routes send audio to a service that bills it, and pace imports at playback speed.
  var isCloud: Bool { self != .apple }

  /// Apple speech (`SpeechAnalyzer`) needs macOS 26 or later.
  static var appleAvailable: Bool {
    if #available(macOS 26, *) { return true }
    return false
  }
}

/// Where live captions get their audio. The synthesized coding stores the case name, so an
/// unknown case fails to decode and the caller falls back to system audio.
enum AudioSource: Codable, Hashable {
  /// Every app except Doot.
  case systemAudio
  /// One app and its helper processes. `name` is kept so the UI can show the app while it is closed.
  case app(bundleID: String, name: String)
  /// The default input device, for speech in the same room.
  case microphone

  /// The name in the Setup picker.
  var label: String {
    switch self {
    case .systemAudio: return "All system audio"
    case .app(_, let name): return name
    case .microphone: return "Microphone"
    }
  }

  /// What Doot listens to, as in "Listening to …".
  var heard: String {
    switch self {
    case .systemAudio: return "system audio"
    case .app(_, let name): return name
    case .microphone: return "the microphone"
    }
  }

  /// What a speech service receives, for privacy text.
  var sentAudio: String {
    switch self {
    case .systemAudio: return "the system audio"
    case .app(_, let name): return "the audio from \(name)"
    case .microphone: return "the microphone audio"
    }
  }

  /// The app choices for the Setup picker, sorted by name. A saved app that is not playing now
  /// stays in the list, so the picker can still show it as selected.
  static func appChoices(playing: [AudioSource], keeping saved: AudioSource) -> [AudioSource] {
    var list = playing.filter { if case .app = $0 { return true } else { return false } }
    if case .app(let id, _) = saved {
      list.removeAll { if case .app(id, _) = $0 { return true } else { return false } }
      list.append(saved)
    }
    return list.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
  }
}

/// How long History keeps saved sessions. The raw value is the number of days; 0 keeps them.
enum HistoryRetention: Int, Codable, CaseIterable {
  case forever = 0, week = 7, month = 30, quarter = 90

  var label: String {
    self == .forever ? "Keep until deleted" : "\(rawValue) days"
  }

  /// Choosing a shorter period deletes saved sessions, so only that choice needs a confirmation.
  func needsConfirmation(replacing old: HistoryRetention) -> Bool {
    self != .forever && (old == .forever || rawValue < old.rawValue)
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

  /// Sarvam's choices: English and Indian languages. The core decides which pairs translate.
  static func sarvamChoices(source: Bool, from sourceLanguage: String) -> [Self] {
    (source ? sarvamCodes : sarvamTargetCodes)
      .filter { source || sarvamTranslationSupports(source: sourceLanguage, target: $0) }
      .map { Self(id: $0) }
  }

  /// Languages Sarvam recognizes (Saaras), with automatic detection first.
  static let sarvamCodes = ["auto"] + sarvamTargetCodes.filter { sarvamSpeechSupports(language: $0) }
  static let sarvamTargetCodes = [
    "en", "hi", "bn", "gu", "kn", "ml", "mr", "or", "pa", "ta", "te", "as", "ur", "ne", "kok", "ks",
    "sd", "sa", "sat", "mni", "brx", "mai", "doi",
  ]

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
