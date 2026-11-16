import AppKit
import DootCore
import SwiftUI
import UniformTypeIdentifiers

/// Runs one blocking capture session on a worker thread. Tests inject a fake for the hardware.
typealias SessionRunner = @Sendable (
  EngineSettings, EventJournal, @escaping @Sendable () throws -> Void,
  @escaping @Sendable (String) -> Void
) throws -> Void

/// Tests replace Apple preparation without loading speech frameworks or language assets.
typealias HostedSessionRunner = @Sendable (
  HostedSettings, EventJournal, @escaping @Sendable () throws -> Void,
  @escaping @Sendable (String) -> Void
) throws -> Void

/// Tests replace the file worker without opening a panel, speech assets, or a network connection.
typealias ImportSessionRunner = @Sendable (
  URL, EngineSettings, SpeechRoute, EventJournal, @escaping @Sendable () throws -> Void,
  @escaping @Sendable (ImportProgress) -> Void, @escaping @Sendable () -> Void
) throws -> ImportSessionMatch

/// Tests replace the network download. It reports progress and returns the saved file.
typealias MediaDownloader = @Sendable (URL, @escaping @Sendable (DownloadProgress) -> Void) async throws -> URL

/// Owns recording and presentation for the lifetime of the menu bar app.
@MainActor
final class AppModel: ObservableObject {
  /// System Settings pane for System Audio Recording, then the general Privacy pane as fallback.
  /// Apple does not document these anchors. `Privacy_AudioCapture` was found in this Mac's Settings
  /// search index ("Allow applications to record your system audio"); it is unchecked on 14.x.
  static let audioPermissionURLs = [
    "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
    "x-apple.systempreferences:com.apple.preference.security?Privacy",
  ].compactMap(URL.init(string:))
  /// The Microphone privacy pane, then the general Privacy pane as fallback.
  static let microphonePermissionURLs = [
    "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
    "x-apple.systempreferences:com.apple.preference.security?Privacy",
  ].compactMap(URL.init(string:))

  @Published private(set) var preferences: CaptionPreferences
  @Published private(set) var snapshot = SessionSnapshot()
  @Published var geminiKey = ""
  @Published var sarvamKey = ""
  @Published var openaiKey = ""
  @Published var message: String?
  @Published private(set) var keyStatus = ""
  /// Keychain accounts read without an error. Only these are saved back, so a failed read
  /// never erases a stored key, and one broken key does not block the other route.
  @Published private(set) var loadedKeys: Set<String> = []
  /// The chosen route's key was read. Apple needs no key.
  var keysLoaded: Bool { routeAccount.map(loadedKeys.contains) ?? false }
  @Published private(set) var overlayVisible = true
  @Published private(set) var clickThrough = false
  @Published private(set) var quitting = false
  @Published private(set) var eventLog: [String] = []
  @Published private(set) var captionLag = CaptionLagSummary()
  /// Seconds of audio sent to the service in the current or last capture.
  @Published private(set) var sessionSentSeconds = 0.0
  /// Bumped when a History prune finishes, so the History page reloads its list.
  @Published private(set) var historyRevision = 0
  @Published private(set) var historyPruneError: String?
  /// Only the Settings buttons change it. Capture never downloads the model.
  @Published private(set) var speakerModel = SpeakerModelState.missing
  @Published var settingsPage = SettingsPage.setup
  /// Folder for saved sessions. Capture writes it and the History page reads it.
  let historyDirectory: URL
  let speakerModels: SpeakerModelStore
  private var speakerModelTask: Task<Void, Never>?
  private let preview: Bool
  private var store = CaptionStore()
  private var journal: EventJournal?
  private var sessionID = UUID()
  private var overlay: OverlayPanelController?
  private var settingsWindow: NSWindow?
  private var expiryTimer: Timer?
  private var shortcut: CaptureShortcut?
  private var eventTask: Task<Void, Never>?
  private var logTask: Task<Void, Never>?
  private var demoTask: Task<Void, Never>?
  private var usageTask: Task<Void, Never>?
  private var importProgressTask: Task<Void, Never>?
  private var importAlert: NSAlert?
  private var downloadTask: Task<Void, Never>?
  private let runner: SessionRunner?
  private let appleRunner: HostedSessionRunner?
  private let importRunner: ImportSessionRunner?
  private let downloader: MediaDownloader?
  private let offersImportExport: Bool
  private let ledger: UsageLedger
  private let defaults: UserDefaults
  private var limit = SessionLimit()
  /// "Pause after" as it was when the capture started.
  private var limitMinutes = 0
  private var lastSentSeconds = 0.0
  private var sessionRoute = SpeechRoute.gemini
  /// The audio source of the running or last capture. Imports ignore it.
  private(set) var sessionSource = AudioSource.systemAudio
  /// Shared by Setup and the overlay. An empty list means no supported language was found yet.
  @Published private(set) var appleChoices = AppleLanguageChoices(speech: [], translation: [])
  /// How long a stop may take before the UI says what it is waiting for.
  var stopNoticeDelay = Duration.seconds(4)
  /// Scales the pauses of the sample captions. Tests use a small value.
  var demoTimeScale = 1.0
  /// How often the usage meter reads the sent audio. Tests use a small value.
  var usagePollInterval = Duration.seconds(1)

  /// Tests pass a throwaway `defaults` suite and a fixed `now`, so the real defaults stay untouched.
  init(
    preview: Bool = false, runner: SessionRunner? = nil, appleRunner: HostedSessionRunner? = nil,
    defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
    importRunner: ImportSessionRunner? = nil, offersImportExport: Bool = true,
    historyDirectory: URL? = nil, downloader: MediaDownloader? = nil, speakerModels: SpeakerModelStore? = nil
  ) {
    self.preview = preview
    self.runner = runner
    self.appleRunner = appleRunner
    self.importRunner = importRunner
    self.downloader = downloader
    self.offersImportExport = offersImportExport
    self.defaults = defaults
    ledger = UsageLedger(defaults: defaults, now: now)
    let appFolder = URL.applicationSupportDirectory
      .appending(path: Bundle.main.bundleIdentifier ?? "dev.doot.phase2", directoryHint: .isDirectory)
    self.historyDirectory = historyDirectory ?? appFolder.appending(path: "History", directoryHint: .isDirectory)
    self.speakerModels = speakerModels
      ?? .standard(root: appFolder.appending(path: "SpeakerModel", directoryHint: .isDirectory))
    preferences = preview ? CaptionPreferences() : CaptionPreferences.load(from: defaults)
    speakerModel = self.speakerModels.installed == nil ? .missing : .ready
  }

  var languagesLocked: Bool { snapshot.phase.isRunning || quitting }

  /// The model folder for the next session, or nil when speaker colours are off or not downloaded.
  private var speakerModelForSession: URL? {
    preferences.speakerColours && speakerModel == .ready ? speakerModels.installed : nil
  }

  /// missing/failed → downloading → ready/failed; Cancel → missing. Progress hops to the main actor.
  func downloadSpeakerModel() {
    switch speakerModel {
    case .missing, .failed: break
    case .downloading, .ready: return
    }
    let total = speakerModels.totalBytes
    speakerModel = .downloading(DownloadProgress(name: "speaker model", total: total))
    let store = speakerModels
    speakerModelTask = Task { [weak self] in
      do {
        try await store.install { progress in
          Task { @MainActor [weak self] in
            guard let self, case .downloading = self.speakerModel else { return }
            self.speakerModel = .downloading(progress)
          }
        }
        guard let folder = store.installed else { throw SpeakerModelError.disk("The model folder is incomplete.") }
        do { try await store.prepare(folder) } catch {
          // A model that does not load must not look installed. Try Again downloads it again.
          do { try store.remove() } catch { NSLog("Doot: could not delete an unusable speaker model. %@", error.localizedDescription) }
          throw SpeakerModelError.unusable(error.localizedDescription)
        }
        self?.speakerModel = .ready
      } catch is CancellationError {
        self?.speakerModel = .missing
      } catch {
        self?.speakerModel = .failed(error.localizedDescription)
      }
      self?.speakerModelTask = nil
    }
  }

  func cancelSpeakerModelDownload() {
    speakerModelTask?.cancel()
  }

  /// A running session reads the model files, so Remove waits until it ends.
  func removeSpeakerModel() {
    guard speakerModel == .ready, !snapshot.phase.isRunning else { return }
    do {
      try speakerModels.remove()
      speakerModel = .missing
    } catch {
      message = "Could not remove the speaker model. \(error.localizedDescription)"
    }
  }
  /// The route of the running session, or the next one when idle.
  var activeRoute: SpeechRoute { snapshot.phase.isActive ? sessionRoute : preferences.speechRoute }
  var onDevice: Bool { activeRoute == .apple }

  /// Apple choices are explicit and come from the platform's supported languages.
  func languageChoices(source: Bool) -> [CaptionLanguage] {
    switch preferences.speechRoute {
    case .gemini: return CaptionLanguage.choices(allowingAuto: source, transcribing: source && !preferences.translates)
    case .sarvam: return CaptionLanguage.sarvamChoices(source: source, from: preferences.sourceLanguage)
    // ponytail: Gemini's list; OpenAI publishes none, so a refused language fails at connect.
    case .openai: return CaptionLanguage.choices(allowingAuto: source)
    case .apple: break
    }
    let codes = source ? appleChoices.speech : appleChoices.translation
    return codes.map { CaptionLanguage(id: $0) }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
  }

  func refreshAppleChoices() async {
    guard #available(macOS 26, *) else { return }
    appleChoices = await AppleRoute.choices()
  }
  var captureLabel: String {
    switch snapshot.phase {
    case .idle, .failed: return "Start Capturing"
    case .starting: return "Cancel Starting"
    case .capturing, .paused: return "Stop Capturing"
    case .stopping: return "Stopping…"
    case .demo: return "Stop Preview"
    case .downloading, .preparingImport, .importing, .importPaused, .finishingImport: return "Cancel Import"
    }
  }

  /// Seconds sent to the service in this calendar month, over all captures.
  var monthSentSeconds: Double { ledger.monthSeconds }

  /// The menu and overlay label for pause. `nil` when there is nothing to pause or resume.
  var pauseLabel: String? {
    switch snapshot.phase {
    case .capturing, .importing: return "Pause Captions"
    case .paused, .importPaused: return "Resume Captions"
    default: return nil
    }
  }

  nonisolated static let liveRunner: SessionRunner = { settings, journal, onReady, progress in
    try LiveSession.run(settings: settings, journal: journal, onReady: onReady, progress: progress)
  }

  func launch() {
    guard overlay == nil else { return }
    overlay = OverlayPanelController(model: self)
    overlay?.show()
    if !preview {
      loadKeys()
      if preferences.speechRoute == .apple { Task { await refreshAppleChoices() } }
      shortcut = CaptureShortcut { [weak self] in self?.toggleCapture() }
      if shortcut?.registered == false { message = "⌘⇧D is unavailable. Use the menu bar capture control." }
      pruneHistory()
    }
    expiryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, !self.preview else { return }
        self.store.expire(now: Date(), translating: self.preferences.translates, running: self.snapshot.phase.isRunning)
        if self.snapshot.lines != self.store.lines { self.snapshot.lines = self.store.lines }
      }
    }
  }

  /// Applies and persists options without including credentials in preferences.
  func updatePreferences(_ update: (inout CaptionPreferences) -> Void) {
    var next = preferences
    update(&next)
    next.normalize()
    preferences = next
    guard !preview else { return }
    do {
      defaults.set(try JSONEncoder().encode(next), forKey: "phase4.preferences")
    } catch { message = "Could not save app preferences." }
  }

  /// The Keychain account of the chosen cloud route.
  private var routeAccount: String? {
    switch preferences.speechRoute {
    case .gemini: return "gemini"
    case .sarvam: return "sarvam"
    case .openai: return "openai"
    case .apple: return nil
    }
  }

  /// Every cloud key loads: Sarvam and OpenAI captions can still use the Gemini key to learn names.
  /// Each key loads on its own, so one Keychain error affects only that key.
  func loadKeys() {
    guard preferences.speechRoute.isCloud, !preview, !languagesLocked else { return }
    var loaded: Set<String> = []
    var problems: [String] = []
    do { geminiKey = try Keychain.read("gemini"); loaded.insert("gemini") } catch { problems.append("Gemini key: \(error.localizedDescription)") }
    do { sarvamKey = try Keychain.read("sarvam"); loaded.insert("sarvam") } catch { problems.append("Sarvam key: \(error.localizedDescription)") }
    do { openaiKey = try Keychain.read("openai"); loaded.insert("openai") } catch { problems.append("OpenAI key: \(error.localizedDescription)") }
    loadedKeys = loaded
    keyStatus = problems.isEmpty ? "Keys loaded from Keychain." : problems.joined(separator: " ")
  }

  @discardableResult
  func saveKeys() -> Bool {
    guard preferences.speechRoute.isCloud, !preview, keysLoaded, !languagesLocked else { return false }
    geminiKey = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    sarvamKey = sarvamKey.trimmingCharacters(in: .whitespacesAndNewlines)
    openaiKey = openaiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    var problems: [String] = []
    var routeSaved = false
    for (account, value) in [("gemini", geminiKey), ("sarvam", sarvamKey), ("openai", openaiKey)] where loadedKeys.contains(account) {
      do {
        try Keychain.save(value, account: account)
        if account == routeAccount { routeSaved = true }
      } catch {
        problems.append("\(SpeechRoute(rawValue: account)?.serviceName ?? account) key: \(error.localizedDescription)")
      }
    }
    keyStatus = problems.isEmpty ? "Keys saved to Keychain." : problems.joined(separator: " ")
    return routeSaved
  }

  func toggleCapture() {
    guard !preview, !quitting, snapshot.phase != .stopping else { return }
    if snapshot.phase == .demo { stopDemo(); return }
    if snapshot.phase.isActive { stop(); return }
    if let service = preferences.speechRoute.serviceName {
      guard keysLoaded, !speechKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        message = "Save a \(service) API key in Setup before starting."
        showSettings()
        return
      }
      guard saveKeys() else { message = keyStatus; showSettings(); return }
    }
    start()
  }

  /// The key of the chosen cloud route. Apple needs none.
  private var speechKey: String {
    switch preferences.speechRoute {
    case .gemini: return geminiKey
    case .sarvam: return sarvamKey
    case .openai: return openaiKey
    case .apple: return ""
    }
  }

  /// The Gemini key that context learning uses, or `nil` when learning is off for this session.
  private func learningKey(_ options: CaptionPreferences) -> String? {
    let key = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    return options.learnNames && options.speechRoute.isCloud && !key.isEmpty ? key : nil
  }

  /// Uses the existing capture worker and preserves the serial callback order on the main queue.
  /// A `temporary` import file is deleted when the worker ends, however the import ends.
  func start(importURL: URL? = nil, temporary: Bool = false) {
    // A second session would orphan the first worker and its capture. The sample captions run alone.
    guard !snapshot.phase.isRunning else { return }
    if let importURL {
      guard MediaFileReader.isLocalFile(importURL) else { refuseImport(MediaFileError.localFilesOnly.localizedDescription); return }
      guard preferences.saveHistory else {
        refuseImport("Turn on Save new caption sessions in History before importing a file.", recovery: .history)
        return
      }
    }
    let id = UUID()
    sessionID = id
    store = CaptionStore()
    snapshot = SessionSnapshot(phase: importURL == nil ? .starting : .preparingImport)
    if let importURL { snapshot.fileImport = ImportProgress(name: importURL.lastPathComponent) }
    if importURL != nil { message = nil }
    eventLog = []
    captionLag = CaptionLagSummary()
    sessionSentSeconds = 0
    lastSentSeconds = 0
    limit = SessionLimit()
    let options = preferences
    let speakerModel = speakerModelForSession
    sessionRoute = options.speechRoute
    sessionSource = options.audioSource
    let source = options.audioSource
    limitMinutes = options.speechRoute == .apple ? 0 : options.sessionLimitMinutes
    // The Advanced model names are Gemini models, so Sarvam and OpenAI keep their defaults.
    let service: SpeechService = switch options.speechRoute {
    case .sarvam: .sarvam
    case .openai: .openAi
    case .gemini, .apple: .gemini
    }
    let settings = EngineSettings(
      srcLang: options.sourceLanguage, dstLang: options.translates ? options.targetLanguage : nil,
      apiKey: speechKey, service: service,
      historyDir: options.saveHistory && !preview ? historyDirectory.path : nil,
      contextHint: options.contextHint, model: options.speechRoute == .gemini ? options.activeModel : nil,
      silenceGate: options.silenceGate, contextKey: learningKey(options), speakerLabels: speakerModel != nil,
      glossary: options.glossaryTerms, nameSearch: options.nameSearch, relayUrl: nil)
    // A blocked UI drops old display updates instead of queuing work without a bound.
    let events = AsyncStream<DootCore.CaptionEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
    let logs = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1_000))
    let fileProgress = AsyncStream<ImportProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
    importProgressTask?.cancel()
    importProgressTask = Task { [weak self] in
      for await progress in fileProgress.stream {
        guard let self, self.sessionID == id, !Task.isCancelled else { return }
        self.snapshot.fileImport = progress
      }
    }
    let listener = EventJournal(receiveEvent: { events.continuation.yield($0) }) {
      logs.continuation.yield($0)
    }
    eventTask?.cancel()
    logTask?.cancel()
    eventTask = Task { [weak self] in
      for await event in events.stream {
        guard let self, self.sessionID == id, !Task.isCancelled else { return }
        self.accept(event)
        if let lag = self.journal?.captionLag, lag != self.captionLag {
          self.captionLag = lag
          // Only live capture shows the late note. A paused or stopping capture clears it.
          if importURL == nil, !self.snapshot.phase.isPaused, self.snapshot.phase != .stopping {
            self.snapshot.lateSeconds = lag.lateSeconds(showing: self.snapshot.lateSeconds != nil)
          }
        }
      }
    }
    logTask = Task { [weak self] in
      for await line in logs.stream {
        guard let self, self.sessionID == id, !Task.isCancelled else { return }
        self.eventLog.append(line)
        if self.eventLog.count > 1_000 { self.eventLog.removeFirst(self.eventLog.count - 1_000) }
      }
    }
    listener.setNoSignalHandler { [weak self] suspected in
      DispatchQueue.main.async {
        guard let self, self.sessionID == id, self.snapshot.phase != .stopping else { return }
        self.snapshot.audioWarning = suspected ? Self.silenceWarning(source) : nil
      }
    }
    journal = listener
    usageTask?.cancel()
    usageTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: self?.usagePollInterval ?? .seconds(1))
        guard let self, self.sessionID == id, self.journal != nil, !Task.isCancelled else { return }
        self.pollUsage()
      }
    }
    let runner = runner
    let appleRunner = appleRunner
    let importRunner = importRunner
    let confirmImport: @Sendable (Double) async -> Bool = { [weak self] duration in
      await self?.confirmCloudImport(duration: duration, id: id) ?? false
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      defer {
        events.continuation.finish()
        logs.continuation.finish()
        fileProgress.continuation.finish()
        if temporary, let importURL, let problem = MediaDownload.remove(importURL) { listener.captureStatus(problem) }
      }
      var failure: CaptionFailure?
      var importResult: ImportSessionMatch?
      do {
        let onReady: @Sendable () throws -> Void = {
          DispatchQueue.main.async {
            guard let self, self.sessionID == id,
              self.snapshot.phase == .starting || self.snapshot.phase == .preparingImport else { return }
            self.snapshot.phase = importURL == nil ? .capturing : .importing
            self.snapshot.notice = nil
          }
        }
        let progress: @Sendable (String) -> Void = { text in
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, self.snapshot.phase != .stopping else { return }
            self.snapshot.notice = text.hasPrefix("Listening") ? nil : text
          }
        }
        if let importURL {
          let report: @Sendable (ImportProgress) -> Void = { fileProgress.continuation.yield($0) }
          let finishing: @Sendable () -> Void = {
            DispatchQueue.main.async {
              guard let self, self.sessionID == id, self.snapshot.phase != .stopping else { return }
              self.snapshot.phase = .finishingImport
            }
          }
          if let importRunner {
            importResult = try importRunner(importURL, settings, options.speechRoute, listener, onReady, report, finishing)
          } else {
            importResult = try FileImportSession.run(url: importURL, settings: settings, route: options.speechRoute,
              journal: listener, soundCues: options.soundCues, speakerModel: speakerModel,
              confirm: confirmImport, onReady: onReady, progress: report, finishing: finishing)
          }
        } else if options.speechRoute == .apple {
          let hosted = HostedSettings(srcLang: settings.srcLang, dstLang: settings.dstLang, historyDir: settings.historyDir)
          if let appleRunner { try appleRunner(hosted, listener, onReady, progress) }
          else { try LiveSession.run(hosted: hosted, journal: listener, onReady: onReady,
            soundCues: options.soundCues, source: source, progress: progress) }
        } else if let runner { try runner(settings, listener, onReady, progress) }
        else { try LiveSession.run(settings: settings, journal: listener, onReady: onReady,
          soundCues: options.soundCues, speakerModel: speakerModel, source: source, progress: progress) }
      } catch SessionError.cancelled {
        // Stop releases capture and the engine on this worker before the UI becomes idle.
      } catch is CancellationError {
        if !listener.isCancelled { failure = CaptionFailure(message: "The file import was interrupted. Try again.") }
      } catch {
        if listener.isCancelled {
          // After a user stop, a banner would only confuse; the bounded event log keeps the error.
          listener.captureStatus("Stopped with error: \(Self.describe(error))")
        } else if case SessionError.audioAccess(let message) = error {
          failure = CaptionFailure(message: message,
            recovery: importURL == nil && source == .microphone ? .microphonePermission : .audioPermissions)
        } else if case SessionError.settings(let message) = error {
          failure = CaptionFailure(message: message)
        } else {
          // A rejected setting (for example a model name) is fixed in Settings, not by Retry.
          var recovery: FailureRecovery? = importURL == nil ? .retry : nil
          if case .InvalidSettings? = error as? EngineError { recovery = nil }
          failure = CaptionFailure(message: Self.describe(error), recovery: recovery)
        }
      }
      let completedFailure = failure
      let completedImport = importResult
      Task { @MainActor in
        guard let self, self.sessionID == id else { return }
        await self.eventTask?.value
        await self.logTask?.value
        await self.importProgressTask?.value
        self.snapshot.phase = completedFailure == nil ? .idle : .failed
        self.snapshot.notice = nil
        self.snapshot.audioWarning = nil
        self.snapshot.pauseReason = nil
        self.snapshot.fileImport = nil
        self.snapshot.lateSeconds = nil
        if let completedFailure { self.snapshot.failure = completedFailure }
        // The engine has stopped, so this last read counts everything that was sent.
        self.pollUsage()
        self.journal = nil
        self.historyRevision += 1
        if importURL != nil {
          if listener.isCancelled || (completedImport == nil && completedFailure == nil) {
            self.snapshot.notice = "Import cancelled. Any captions made so far stay in History."
            self.message = self.snapshot.notice
          } else if completedFailure == nil, let completedImport {
            self.finishImport(completedImport)
          }
        }
      }
    }
  }

  /// The no-signal banner names the source and the privacy pane that matches it.
  nonisolated static func silenceWarning(_ source: AudioSource) -> CaptionFailure {
    switch source {
    case .systemAudio:
      return CaptionFailure(
        message: "Only silence is arriving. Nothing may be playing, or Doot may lack System Audio Recording access.",
        recovery: .audioPermissions)
    case .app(_, let name):
      return CaptionFailure(
        message: "Only silence is arriving from \(name). It may not be playing, or Doot may lack System Audio Recording access.",
        recovery: .audioPermissions)
    case .microphone:
      return CaptionFailure(
        message: "Only silence is arriving from the microphone. It may be muted, or Doot may lack Microphone access.",
        recovery: .microphonePermission)
    }
  }

  /// Plain text for an error. The generated `EngineError` text repeats the Swift type names.
  nonisolated static func describe(_ error: Error) -> String {
    switch error as? EngineError {
    case .InvalidSettings(let message), .InvalidAudio(let message), .Start(let message): message
    case nil: error.localizedDescription
    }
  }

  /// Reads the sent audio, adds the new part to this month, and enforces the session limit.
  private func pollUsage() {
    guard let journal else { return }
    guard sessionRoute.isCloud else { sessionSentSeconds = 0; return }
    let sent = journal.sentSeconds
    if sent > lastSentSeconds {
      ledger.add(sent - lastSentSeconds)
      lastSentSeconds = sent
    }
    if sent != sessionSentSeconds { sessionSentSeconds = sent }
    if (snapshot.phase == .capturing || snapshot.phase == .importing), limit.reached(sent: sent, minutes: limitMinutes) {
      pause(reason: "Session limit reached (\(limitMinutes) min). Resume to continue.")
    }
  }

  /// The picker and drop target enter through the same local-file and activity checks.
  func beginMediaImport(_ url: URL) {
    guard !quitting else { return }
    guard MediaFileReader.isLocalFile(url) else { refuseImport(MediaFileError.localFilesOnly.localizedDescription); return }
    guard canBeginImport() else { return }
    if !overlayVisible { toggleOverlay() }
    start(importURL: url)
  }

  /// The checks every import needs before it uses a file or the network. Refusals explain themselves.
  private func canBeginImport() -> Bool {
    guard !snapshot.phase.isRunning else {
      message = "Stop capture, the sample preview, or the current import before importing a file."
      return false
    }
    guard preferences.saveHistory else {
      refuseImport("Turn on Save new caption sessions in History before importing a file.", recovery: .history)
      return false
    }
    if let service = preferences.speechRoute.serviceName, importRunner == nil,
      !keysLoaded || speechKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      refuseImport("Save a \(service) API key in Setup before importing a file.")
      return false
    }
    return true
  }

  /// Checks the link and the app state, then downloads the file. The saved file goes through
  /// `start(importURL:)` like a local file. Nothing touches the network before the checks pass.
  func beginURLImport(_ text: String) {
    guard !quitting else { return }
    guard let url = MediaDownload.parse(text) else {
      refuseImport(MediaDownloadError.invalidURL.localizedDescription)
      return
    }
    guard canBeginImport() else { return }
    if !overlayVisible { toggleOverlay() }
    let id = UUID()
    sessionID = id
    store = CaptionStore()
    snapshot = SessionSnapshot(phase: .downloading)
    snapshot.download = DownloadProgress(name: MediaDownload.fileName(for: url, mimeType: nil))
    message = nil
    let download = downloader ?? { try await MediaDownload.download($0, progress: $1) }
    downloadTask = Task { [weak self] in
      do {
        let file = try await download(url) { progress in
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, self.snapshot.phase == .downloading else { return }
            self.snapshot.download = progress
          }
        }
        self?.finishDownload(file, id: id)
      } catch is CancellationError {
        // `stop()` already returned the app to idle.
      } catch {
        self?.failDownload(error, id: id)
      }
    }
  }

  /// Hands the saved file to the local import path. If that path refuses it, the file is deleted.
  private func finishDownload(_ file: URL, id: UUID) {
    guard sessionID == id, snapshot.phase == .downloading else { discard(file); return }
    snapshot = SessionSnapshot()
    downloadTask = nil
    start(importURL: file, temporary: true)
    if !snapshot.phase.isImport { discard(file) }
  }

  private func failDownload(_ error: Error, id: UUID) {
    guard sessionID == id, snapshot.phase == .downloading else { return }
    snapshot = SessionSnapshot()
    downloadTask = nil
    refuseImport(error.localizedDescription)
  }

  private func discard(_ file: URL) {
    if let problem = MediaDownload.remove(file) { eventLog.append(problem) }
  }

  /// A download has no worker to wait for, so cancel returns straight to idle.
  private func cancelDownload() {
    downloadTask?.cancel()
    downloadTask = nil
    sessionID = UUID()
    store = CaptionStore()
    snapshot = SessionSnapshot()
    snapshot.notice = "Import cancelled."
    message = snapshot.notice
  }

  func chooseMediaFile() {
    guard !snapshot.phase.isRunning, !quitting else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.audio, .movie]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.prompt = "Import"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    beginMediaImport(url)
  }

  /// Rejects invalid drops without disturbing an active session.
  @discardableResult
  func importDroppedFiles(_ urls: [URL]) -> Bool {
    guard !clickThrough else { return false }
    guard urls.count == 1, let url = urls.first else {
      refuseImport("Drop one local audio or video file or one HTTPS link at a time.")
      return false
    }
    // A link dragged from a browser arrives as a web URL, not a file URL.
    if !url.isFileURL {
      beginURLImport(url.absoluteString)
      return snapshot.phase == .downloading
    }
    beginMediaImport(url)
    return MediaFileReader.isLocalFile(url) && snapshot.phase.isImport
  }

  private func refuseImport(_ text: String, recovery: FailureRecovery? = nil) {
    message = text
    guard !snapshot.phase.isRunning else { return }
    snapshot.phase = .failed
    snapshot.failure = CaptionFailure(message: text, recovery: recovery)
  }

  /// This standard alert appears before a network engine or billable audio exists.
  private func confirmCloudImport(duration: Double, id: UUID) -> Bool {
    guard sessionID == id, snapshot.phase == .preparingImport, !quitting else { return false }
    let alert = NSAlert()
    let service = sessionRoute.serviceName ?? "the service"
    alert.messageText = "Import with \(sessionRoute.label)?"
    alert.informativeText = "This takes about \(UsageFormat.duration(duration)), as long as the file. \(service) receives and bills this audio."
    alert.addButton(withTitle: "Import")
    alert.addButton(withTitle: "Cancel")
    importAlert = alert
    defer { importAlert = nil }
    NSApp.activate(ignoringOtherApps: true)
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// Offers subtitles only for an unambiguous new session. Cancelling the panel keeps History.
  private func finishImport(_ result: ImportSessionMatch) {
    switch result {
    case .noTranscript:
      snapshot.notice = "No transcript was produced. No speech may have been found."
      message = snapshot.notice
    case .ambiguous, .noMatch:
      snapshot.notice = "Captions are in History. The import session could not be identified. Export it from History."
      message = snapshot.notice
    case .session(let summary):
      snapshot.notice = "Import finished. Captions are saved in History."
      message = snapshot.notice
      guard offersImportExport, !quitting else { return }
      let subtitles = SubtitleSavePanel(summary: summary)
      guard let (url, format) = subtitles.choose() else { return }
      let directory = historyDirectory.path
      Task {
        do {
          try await HistoryIO.run {
            let content = try historyExport(dir: directory, id: summary.id, format: format)
            try content.write(to: url, atomically: true, encoding: .utf8)
          }
          message = "Saved \(url.lastPathComponent)."
        } catch { message = "Could not save subtitles. \(HistoryIO.message(for: error))" }
      }
    }
  }

  /// Deletes saved sessions older than the retention setting, off the main thread, then asks the
  /// History page to reload. A failure stays in `historyPruneError`.
  func pruneHistory() {
    guard !preview else { return }
    let days = UInt32(preferences.historyRetention.rawValue)
    let directory = historyDirectory.path
    guard days > 0 else { historyPruneError = nil; return }
    Task {
      do {
        _ = try await HistoryIO.run { try historyPrune(dir: directory, maxAgeDays: days) }
        historyPruneError = nil
      } catch {
        historyPruneError = "Could not delete old sessions. \(HistoryIO.message(for: error))"
      }
      historyRevision += 1
    }
  }

  /// Stops sending audio. The core saves the open caption. The same History session continues on
  /// resume. `reason` is shown when Doot, not the user, pauses.
  func pause(reason: String? = nil) {
    guard snapshot.phase == .capturing || snapshot.phase == .importing, !quitting else { return }
    snapshot.pauseReason = reason
    snapshot.lateSeconds = nil
    snapshot.phase = snapshot.phase == .importing ? .importPaused : .paused
    journal?.setPaused(true)
  }

  /// Sends audio again and grants a full new interval of the session limit.
  func resume() {
    guard snapshot.phase.isPaused, !quitting else { return }
    limit.restart(at: journal?.sentSeconds ?? 0)
    snapshot.pauseReason = nil
    snapshot.phase = snapshot.phase == .importPaused ? .importing : .capturing
    journal?.setPaused(false)
  }

  func togglePause() {
    if snapshot.phase.isPaused { resume() } else { pause() }
  }

  private func accept(_ event: DootCore.CaptionEvent) {
    let accepted = store.accept(event)
    snapshot.lines = store.lines
    switch event {
    case .error(let message): snapshot.failure = CaptionFailure(message: message)
    case .account(let problem): snapshot.failure = CaptionFailure(message: EventJournal.accountMessage(problem))
    case .context(let title, let names): snapshot.listeningTo = SessionSnapshot.listeningTo(title: title, names: names)
    case .status(let text):
      if snapshot.phase != .stopping {
        let connected = text == connectedStatus()
        snapshot.notice = connected ? nil : text
        if connected { snapshot.failure = nil }
      }
    case .translation(let segment, let committed, _, let status, _) where accepted && status == .final:
      // A translated line shows the service works again, so an old notice is out of date.
      if snapshot.phase != .stopping, journal?.isCue(segment: segment) != true { snapshot.notice = nil }
      overlay?.announce(committed)
    default: break
    }
  }

  /// Starts or stops the sample captions. They never run beside a real capture.
  func toggleDemo() {
    if snapshot.phase == .demo { stopDemo() } else { startDemo() }
  }

  /// Plays `DemoCaptions` through `accept`, the path real events take. It makes no engine, reads
  /// no key, captures no audio, and writes no History.
  func startDemo() {
    guard !snapshot.phase.isRunning, !quitting else { return }
    let id = UUID()
    sessionID = id
    store = CaptionStore()
    snapshot = SessionSnapshot(phase: .demo)
    if !overlayVisible { toggleOverlay() }
    let steps = DemoCaptions.script(translating: preferences.translates,
      speakers: speakerModelForSession != nil)
    demoTask = Task { [weak self, scale = demoTimeScale] in
      for step in steps {
        try? await Task.sleep(for: step.delay * scale)
        guard let self, self.sessionID == id, !Task.isCancelled else { return }
        self.accept(step.event)
      }
      // The last captions stay and fade like those of a real capture.
      guard let self, self.sessionID == id else { return }
      self.snapshot.phase = .idle
      self.demoTask = nil
    }
  }

  func stopDemo() {
    guard snapshot.phase == .demo else { return }
    demoTask?.cancel()
    demoTask = nil
    sessionID = UUID()
    store = CaptionStore()
    snapshot = SessionSnapshot()
  }

  func stop() {
    guard snapshot.phase.isActive, snapshot.phase != .stopping else { return }
    if snapshot.phase == .downloading { cancelDownload(); return }
    snapshot.phase = .stopping
    snapshot.pauseReason = nil
    snapshot.lateSeconds = nil
    snapshot.notice = "Stopping…"
    journal?.cancel()
    if let importAlert {
      NSApp.abortModal()
      importAlert.window.orderOut(nil)
    }
    // The worker can block in Core Audio or the engine, for example behind a permission prompt.
    let id = sessionID
    Task { [delay = stopNoticeDelay] in
      try? await Task.sleep(for: delay)
      guard sessionID == id, snapshot.phase == .stopping else { return }
      snapshot.notice = "Still stopping. macOS may be waiting on an audio permission prompt or device."
    }
  }

  func toggleOverlay() {
    overlayVisible.toggle()
    if overlayVisible { overlay?.show() } else { overlay?.hide() }
  }

  func toggleClickThrough() {
    clickThrough.toggle()
    overlay?.setClickThrough(clickThrough)
  }

  func resetOverlay() { overlay?.resetPosition() }

  func openAudioPermissions() {
    for url in Self.audioPermissionURLs where NSWorkspace.shared.open(url) { return }
  }

  func openMicrophonePermissions() {
    for url in Self.microphonePermissionURLs where NSWorkspace.shared.open(url) { return }
  }

  /// Runs the button for a failure's recovery; `nil` opens Settings.
  func recover(_ recovery: FailureRecovery?) {
    switch recovery {
    case .audioPermissions: openAudioPermissions()
    case .microphonePermission: openMicrophonePermissions()
    case .retry: toggleCapture()
    case .history: showSettings(page: .history)
    case nil: showSettings()
    }
  }

  func showSettings() { showSettings(page: .setup) }

  func showSettings(page: SettingsPage) {
    settingsPage = page
    if settingsWindow == nil {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
      window.title = "Doot Settings"
      window.identifier = DootWindow.settings
      window.titlebarAppearsTransparent = true
      window.toolbarStyle = .unified
      window.appearance = NSAppearance(named: .darkAqua)
      window.isReleasedWhenClosed = false
      window.minSize = NSSize(width: 760, height: 520)
      window.contentViewController = NSHostingController(rootView: DootSettingsView(model: self, page: page))
      if !preview {
        window.setFrameAutosaveName("DootRustSettings")
        if !window.setFrameUsingName("DootRustSettings") { window.center() }
      } else { window.center() }
      settingsWindow = window
    }
    settingsWindow?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  /// Waits up to `timeout` for the worker. A hung worker must not block quit; exiting the
  /// process releases the private tap and aggregate device.
  func shutdown(timeout: Duration = .seconds(5)) async {
    quitting = true
    stopDemo()
    stop()
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while snapshot.phase.isActive, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    expiryTimer?.invalidate()
    shortcut = nil
    overlay?.hide()
  }
}
