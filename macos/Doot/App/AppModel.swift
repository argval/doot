import AppKit
import DootCore
import SwiftUI

/// Runs one blocking capture session on a worker thread. Tests inject a fake for the hardware.
typealias SessionRunner = @Sendable (
  EngineSettings, EventJournal, @escaping @Sendable () throws -> Void,
  @escaping @Sendable (String) -> Void
) throws -> Void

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

  @Published private(set) var preferences: CaptionPreferences
  @Published private(set) var snapshot = SessionSnapshot()
  @Published var geminiKey = ""
  @Published var message: String?
  @Published private(set) var keyStatus = ""
  @Published private(set) var keysLoaded = false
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
  /// Folder for saved sessions. Capture writes it and the History page reads it.
  let historyDirectory: URL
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
  private let runner: SessionRunner
  private let ledger: UsageLedger
  private let defaults: UserDefaults
  private var limit = SessionLimit()
  /// "Pause after" as it was when the capture started.
  private var limitMinutes = 0
  private var lastSentSeconds = 0.0
  /// How long a stop may take before the UI says what it is waiting for.
  var stopNoticeDelay = Duration.seconds(4)
  /// Scales the pauses of the sample captions. Tests use a small value.
  var demoTimeScale = 1.0
  /// How often the usage meter reads the sent audio. Tests use a small value.
  var usagePollInterval = Duration.seconds(1)

  /// Tests pass a throwaway `defaults` suite and a fixed `now`, so the real defaults stay untouched.
  init(
    preview: Bool = false, runner: @escaping SessionRunner = AppModel.liveRunner,
    defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init
  ) {
    self.preview = preview
    self.runner = runner
    self.defaults = defaults
    ledger = UsageLedger(defaults: defaults, now: now)
    historyDirectory = URL.applicationSupportDirectory
      .appending(path: Bundle.main.bundleIdentifier ?? "dev.doot.phase2", directoryHint: .isDirectory)
      .appending(path: "History", directoryHint: .isDirectory)
    preferences = preview ? CaptionPreferences() : CaptionPreferences.load(from: defaults)
  }

  var languagesLocked: Bool { snapshot.phase.isRunning || quitting }
  var captureLabel: String {
    switch snapshot.phase {
    case .idle, .failed: return "Start Capturing"
    case .starting: return "Cancel Starting"
    case .capturing, .paused: return "Stop Capturing"
    case .stopping: return "Stopping…"
    case .demo: return "Stop Preview"
    }
  }

  /// Seconds sent to the service in this calendar month, over all captures.
  var monthSentSeconds: Double { ledger.monthSeconds }

  /// The menu and overlay label for pause. `nil` when there is nothing to pause or resume.
  var pauseLabel: String? {
    switch snapshot.phase {
    case .capturing: return "Pause Captions"
    case .paused: return "Resume Captions"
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

  func loadKeys() {
    guard !preview, !languagesLocked else { return }
    do {
      geminiKey = try Keychain.read("gemini")
      keysLoaded = true
      keyStatus = "Gemini key loaded from Keychain."
    } catch {
      keysLoaded = false
      keyStatus = error.localizedDescription
    }
  }

  @discardableResult
  func saveKeys() -> Bool {
    guard !preview, keysLoaded, !languagesLocked else { return false }
    do {
      geminiKey = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      try Keychain.save(geminiKey, account: "gemini")
      keyStatus = "Key saved to Keychain."
      return true
    } catch {
      keyStatus = error.localizedDescription
      return false
    }
  }

  func toggleCapture() {
    guard !preview, !quitting, snapshot.phase != .stopping else { return }
    if snapshot.phase == .demo { stopDemo(); return }
    if snapshot.phase.isActive { stop(); return }
    guard keysLoaded, !geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      message = "Save a Gemini API key in Setup before starting."
      showSettings()
      return
    }
    guard saveKeys() else { message = keyStatus; showSettings(); return }
    start()
  }

  /// Uses the existing capture worker and preserves the serial callback order on the main queue.
  func start() {
    // A second session would orphan the first worker and its capture. The sample captions run alone.
    guard !snapshot.phase.isRunning else { return }
    let id = UUID()
    sessionID = id
    store = CaptionStore()
    snapshot = SessionSnapshot(phase: .starting)
    eventLog = []
    captionLag = CaptionLagSummary()
    sessionSentSeconds = 0
    lastSentSeconds = 0
    limit = SessionLimit()
    let options = preferences
    limitMinutes = options.sessionLimitMinutes
    let settings = EngineSettings(
      srcLang: options.sourceLanguage, dstLang: options.translates ? options.targetLanguage : nil,
      apiKey: geminiKey, historyDir: options.saveHistory && !preview ? historyDirectory.path : nil,
      contextHint: options.contextHint, model: options.activeModel, silenceGate: options.silenceGate)
    // A blocked UI drops old display updates instead of queuing work without a bound.
    let events = AsyncStream<DootCore.CaptionEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
    let logs = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1_000))
    let listener = EventJournal(receiveEvent: { events.continuation.yield($0) }) {
      logs.continuation.yield($0)
    }
    eventTask?.cancel()
    logTask?.cancel()
    eventTask = Task { [weak self] in
      for await event in events.stream {
        guard let self, self.sessionID == id, !Task.isCancelled else { return }
        self.accept(event)
        if let lag = self.journal?.captionLag, lag != self.captionLag { self.captionLag = lag }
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
        self.snapshot.audioWarning = suspected
          ? CaptionFailure(
            message: "Only silence is arriving. Nothing may be playing, or Doot may lack System Audio Recording access.",
            recovery: .audioPermissions)
          : nil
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
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      defer {
        events.continuation.finish()
        logs.continuation.finish()
      }
      var failure: CaptionFailure?
      do {
        try runner(settings, listener, {
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, self.snapshot.phase == .starting else { return }
            self.snapshot.phase = .capturing
            self.snapshot.notice = nil
          }
        }, { text in
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, self.snapshot.phase != .stopping else { return }
            self.snapshot.notice = text.hasPrefix("Listening") ? nil : text
          }
        })
      } catch SessionError.cancelled {
        // Stop releases capture and the engine on this worker before the UI becomes idle.
      } catch {
        if listener.isCancelled {
          // After a user stop, a banner would only confuse; the bounded event log keeps the error.
          listener.captureStatus("Stopped with error: \(Self.describe(error))")
        } else if case SessionError.audioAccess(let message) = error {
          failure = CaptionFailure(message: message, recovery: .audioPermissions)
        } else {
          // A rejected setting (for example a model name) is fixed in Settings, not by Retry.
          var recovery: FailureRecovery? = .retry
          if case .InvalidSettings? = error as? EngineError { recovery = nil }
          failure = CaptionFailure(message: Self.describe(error), recovery: recovery)
        }
      }
      let completedFailure = failure
      DispatchQueue.main.async {
        guard let self, self.sessionID == id else { return }
        self.snapshot.phase = completedFailure == nil ? .idle : .failed
        self.snapshot.notice = nil
        self.snapshot.audioWarning = nil
        self.snapshot.pauseReason = nil
        if let completedFailure { self.snapshot.failure = completedFailure }
        // The engine has stopped, so this last read counts everything that was sent.
        self.pollUsage()
        self.journal = nil
      }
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
    let sent = journal.sentSeconds
    if sent > lastSentSeconds {
      ledger.add(sent - lastSentSeconds)
      lastSentSeconds = sent
    }
    if sent != sessionSentSeconds { sessionSentSeconds = sent }
    if snapshot.phase == .capturing, limit.reached(sent: sent, minutes: limitMinutes) {
      pause(reason: "Session limit reached (\(limitMinutes) min). Resume to continue.")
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
    guard snapshot.phase == .capturing, !quitting else { return }
    snapshot.pauseReason = reason
    snapshot.phase = .paused
    journal?.setPaused(true)
  }

  /// Sends audio again and grants a full new interval of the session limit.
  func resume() {
    guard snapshot.phase == .paused, !quitting else { return }
    limit.restart(at: journal?.sentSeconds ?? 0)
    snapshot.pauseReason = nil
    snapshot.phase = .capturing
    journal?.setPaused(false)
  }

  func togglePause() {
    if snapshot.phase == .paused { resume() } else { pause() }
  }

  private func accept(_ event: DootCore.CaptionEvent) {
    let accepted = store.accept(event)
    snapshot.lines = store.lines
    switch event {
    case .error(let message): snapshot.failure = CaptionFailure(message: message)
    case .status(let text):
      if snapshot.phase != .stopping {
        let connected = text == connectedStatus()
        snapshot.notice = connected ? nil : text
        if connected { snapshot.failure = nil }
      }
    case .translation(_, let committed, _, let status, _) where accepted && status == .final:
      // A translated line shows the service works again, so an old notice is out of date.
      if snapshot.phase != .stopping { snapshot.notice = nil }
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
    let steps = DemoCaptions.script(translating: preferences.translates)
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
    snapshot.phase = .stopping
    snapshot.pauseReason = nil
    snapshot.notice = "Stopping…"
    journal?.cancel()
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

  /// Runs the button for a failure's recovery; `nil` opens Settings.
  func recover(_ recovery: FailureRecovery?) {
    switch recovery {
    case .audioPermissions: openAudioPermissions()
    case .retry: toggleCapture()
    case nil: showSettings()
    }
  }

  func showSettings() {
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
      window.contentViewController = NSHostingController(rootView: DootSettingsView(model: self))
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
