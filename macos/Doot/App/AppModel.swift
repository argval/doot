import AppKit
import DootCore
import SwiftUI

/// Owns recording and presentation for the lifetime of the menu bar app.
@MainActor
final class AppModel: ObservableObject {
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

  init(preview: Bool = false) {
    self.preview = preview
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
  private func start() {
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
    journal = listener
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      defer {
        events.continuation.finish()
        logs.continuation.finish()
      }
      var failure: String?
      do {
        try LiveSession.run(settings: settings, journal: listener, onReady: {
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, self.snapshot.phase == .starting else { return }
            self.snapshot.phase = .capturing
            self.snapshot.notice = nil
          }
        }) { text in
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, self.snapshot.phase != .stopping else { return }
            self.snapshot.notice = text.hasPrefix("Listening") ? nil : text
          }
        }
      } catch SessionError.cancelled {
        // Stop releases capture and the engine on this worker before the UI becomes idle.
      } catch { failure = error.localizedDescription }
      let completedFailure = failure
      DispatchQueue.main.async {
        guard let self, self.sessionID == id else { return }
        self.snapshot.phase = completedFailure == nil ? .idle : .failed
        self.snapshot.notice = nil
        if let completedFailure { self.snapshot.failure = CaptionFailure(message: completedFailure) }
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

  private func stop() {
    guard snapshot.phase.isActive, snapshot.phase != .stopping else { return }
    snapshot.phase = .stopping
    snapshot.notice = "Stopping…"
    journal?.cancel()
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
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
      NSWorkspace.shared.open(url)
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

  func shutdown() async {
    quitting = true
    stop()
    while snapshot.phase.isActive { try? await Task.sleep(for: .milliseconds(50)) }
    expiryTimer?.invalidate()
    shortcut = nil
    overlay?.hide()
  }
}
