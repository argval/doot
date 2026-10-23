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
  @Published var deepgramKey = ""
  @Published var llmKey = ""
  @Published var message: String?
  @Published private(set) var keyStatus = ""
  @Published private(set) var keysLoaded = false
  @Published private(set) var overlayVisible = true
  @Published private(set) var clickThrough = false
  @Published private(set) var quitting = false
  @Published private(set) var eventLog: [String] = []
  @Published private(set) var firstSourceDelayMilliseconds: Double?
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
  private let runner: SessionRunner
  /// How long a stop may take before the UI says what it is waiting for.
  var stopNoticeDelay = Duration.seconds(4)

  init(preview: Bool = false, runner: @escaping SessionRunner = AppModel.liveRunner) {
    self.preview = preview
    self.runner = runner
    preferences = preview ? CaptionPreferences() : CaptionPreferences.load()
  }

  var languagesLocked: Bool { snapshot.phase.isActive || quitting }
  var captureLabel: String {
    switch snapshot.phase {
    case .idle, .failed: return "Start Capturing"
    case .starting: return "Cancel Starting"
    case .capturing: return "Stop Capturing"
    case .stopping: return "Stopping…"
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
    }
    expiryTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, !self.preview else { return }
        self.store.expire(now: Date(), translating: self.preferences.translateEnabled, running: self.snapshot.phase.isActive)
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
      UserDefaults.standard.set(try JSONEncoder().encode(next), forKey: "phase4.preferences")
    } catch { message = "Could not save app preferences." }
  }

  func loadKeys() {
    guard !preview, !languagesLocked else { return }
    do {
      let speech = try Keychain.read("deepgram")
      let translation = try Keychain.read("llm")
      deepgramKey = speech
      llmKey = translation
      keysLoaded = true
      keyStatus = "Provider keys loaded from Keychain."
    } catch {
      keysLoaded = false
      keyStatus = error.localizedDescription
    }
  }

  @discardableResult
  func saveKeys() -> Bool {
    guard !preview, keysLoaded, !languagesLocked else { return false }
    do {
      deepgramKey = deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines)
      llmKey = llmKey.trimmingCharacters(in: .whitespacesAndNewlines)
      try Keychain.save(deepgramKey, account: "deepgram")
      try Keychain.save(llmKey, account: "llm")
      keyStatus = "Keys saved to Keychain."
      return true
    } catch {
      keyStatus = error.localizedDescription
      return false
    }
  }

  func toggleCapture() {
    guard !preview, !quitting, snapshot.phase != .stopping else { return }
    if snapshot.phase.isActive { stop(); return }
    guard keysLoaded, !deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      message = "Save a Deepgram key in Setup before starting."
      showSettings()
      return
    }
    if preferences.translateEnabled && (llmKey.isEmpty || preferences.tentativeModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || preferences.finalModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
      message = "Translation needs an LLM key and both model names in Setup."
      showSettings()
      return
    }
    guard saveKeys() else { message = keyStatus; showSettings(); return }
    start()
  }

  /// Uses the existing capture worker and preserves the serial callback order on the main queue.
  func start() {
    // A second session would orphan the first worker and its capture.
    guard !snapshot.phase.isActive else { return }
    let id = UUID()
    sessionID = id
    store = CaptionStore()
    snapshot = SessionSnapshot(phase: .starting)
    eventLog = []
    firstSourceDelayMilliseconds = nil
    let options = preferences
    let settings = EngineSettings(
      srcLang: options.sourceLanguage, dstLang: options.translateEnabled ? options.targetLanguage : nil,
      asrApiKey: deepgramKey, asrModel: options.asrModel.trimmingCharacters(in: .whitespacesAndNewlines),
      llmApiKey: llmKey, llmBaseUrl: options.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
      llmTentativeModel: options.tentativeModel.trimmingCharacters(in: .whitespacesAndNewlines),
      llmFinalModel: options.finalModel.trimmingCharacters(in: .whitespacesAndNewlines),
      llmReasoningEffort: options.reasoningEffort.isEmpty ? nil : options.reasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines),
      translatePartials: options.translatePartials, glossary: options.glossary, maxSegmentMs: options.maxSegmentMs)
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
        if let delay = self.journal?.firstSourceDelayMilliseconds { self.firstSourceDelayMilliseconds = delay }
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
          listener.captureStatus("Stopped with error: \(error.localizedDescription)")
        } else if case SessionError.audioAccess(let message) = error {
          failure = CaptionFailure(message: message, recovery: .audioPermissions)
        } else {
          failure = CaptionFailure(message: error.localizedDescription, recovery: .retry)
        }
      }
      let completedFailure = failure
      DispatchQueue.main.async {
        guard let self, self.sessionID == id else { return }
        self.snapshot.phase = completedFailure == nil ? .idle : .failed
        self.snapshot.notice = nil
        self.snapshot.audioWarning = nil
        if let completedFailure { self.snapshot.failure = completedFailure }
        self.journal = nil
      }
    }
  }

  private func accept(_ event: DootCore.CaptionEvent) {
    let accepted = store.accept(event)
    snapshot.lines = store.lines
    switch event {
    case .error(let message): snapshot.failure = CaptionFailure(message: message)
    case .status(let text):
      if snapshot.phase != .stopping {
        snapshot.notice = text == "ASR connected" ? nil : text
        if text == "ASR connected" { snapshot.failure = nil }
      }
    case .translation(_, let committed, _, let status, _) where accepted && status == .final:
      overlay?.announce(committed)
    default: break
    }
  }

  func stop() {
    guard snapshot.phase.isActive, snapshot.phase != .stopping else { return }
    snapshot.phase = .stopping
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
