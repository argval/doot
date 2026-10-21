import DootCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct DootApp: App {
  var body: some Scene {
    WindowGroup {
      TestWindow()
    }
    .defaultSize(width: 900, height: 740)
  }
}

/// Owns one WAV run and forwards the serial Rust callbacks to the main queue.
@MainActor
final class TestSession: ObservableObject {
  @Published var lines: [String] = []
  @Published var status = "Ready. Choose a WAV file or use the bundled English sample."
  @Published var running = false
  @Published var stopping = false
  private var journal: EventJournal?
  private var sessionID = UUID()

  func start(url: URL, settings: EngineSettings) {
    guard !running else { return }
    let id = UUID()
    sessionID = id
    lines = []
    running = true
    stopping = false
    status = "Starting…"
    let listener = EventJournal { [weak self] line in
      // A serial main-queue hop preserves the dispatcher's callback order.
      DispatchQueue.main.async {
        guard let self, self.sessionID == id else { return }
        self.lines.append(line)
        if self.lines.count > 1_000 { self.lines.removeFirst(self.lines.count - 1_000) }
      }
    }
    journal = listener
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result: String
      do {
        try WAVSession.run(url: url, settings: settings, journal: listener) { message in
          DispatchQueue.main.async {
            guard let self, self.sessionID == id, !self.stopping else { return }
            self.status = message
          }
        }
        result = "Complete. Swift received the final events in order."
      } catch {
        result = error.localizedDescription
      }
      DispatchQueue.main.async {
        guard let self, self.sessionID == id else { return }
        self.status = result
        self.running = false
        self.stopping = false
        self.journal = nil
      }
    }
  }

  func stop() {
    guard running else { return }
    stopping = true
    status = "Stopping…"
    journal?.cancel()
  }
}

/// Uses platform controls for the Phase 2 WAV and FFI verification window.
struct TestWindow: View {
  @StateObject private var session = TestSession()
  @State private var wavURL = Bundle.main.url(forResource: "en", withExtension: "wav")
  @State private var selectingFile = false
  @State private var deepgramKey = ""
  @State private var llmKey = ""
  @State private var keyStatus = ""
  @State private var keysLoaded = false
  @AppStorage("sourceLanguage") private var sourceLanguage = "en"
  @AppStorage("targetLanguage") private var targetLanguage = ""
  @AppStorage("asrModel") private var asrModel = "nova-3"
  @AppStorage("llmBaseURL") private var llmBaseURL = "https://api.openai.com/v1"
  @AppStorage("tentativeModel") private var tentativeModel = ""
  @AppStorage("finalModel") private var finalModel = ""
  @AppStorage("reasoningEffort") private var reasoningEffort = "low"
  @AppStorage("translatePartials") private var translatePartials = true

  private let gap: CGFloat = 12
  private func trimmed(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private var translating: Bool { !trimmed(targetLanguage).isEmpty }
  private var canStart: Bool {
    keysLoaded && wavURL != nil && !trimmed(deepgramKey).isEmpty && !trimmed(sourceLanguage).isEmpty
      && !trimmed(asrModel).isEmpty
      && (!translating
        || (!trimmed(llmKey).isEmpty && !trimmed(tentativeModel).isEmpty
          && !trimmed(finalModel).isEmpty))
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: gap) {
        Text("WAV caption test").font(.title2).bold()
        Text("Phase 2 · Swift → Rust → Swift").foregroundStyle(.secondary)
        GroupBox("Audio") {
          HStack(spacing: gap) {
            Label(wavURL?.lastPathComponent ?? "No WAV selected", systemImage: "waveform")
              .lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Choose WAV…") { selectingFile = true }.frame(minHeight: 44)
            Button("Use sample") {
              wavURL = Bundle.main.url(forResource: "en", withExtension: "wav")
            }
            .frame(minHeight: 44)
          }
          .padding(.horizontal, gap)
        }
        .disabled(session.running)
        GroupBox("Provider configuration") {
          Form {
            SecureField("Deepgram key", text: $deepgramKey)
            TextField("Source language code", text: $sourceLanguage)
            TextField("ASR model", text: $asrModel)
            TextField(
              "Target language code", text: $targetLanguage,
              prompt: Text("Leave empty for transcription only"))
            if translating {
              SecureField("LLM key", text: $llmKey)
              TextField("LLM base URL", text: $llmBaseURL)
              TextField("Tentative model", text: $tentativeModel)
              TextField("Final model", text: $finalModel)
              TextField("Reasoning effort", text: $reasoningEffort, prompt: Text("Optional"))
              Toggle("Translate partial transcripts", isOn: $translatePartials)
            }
            HStack {
              Button("Save keys to Keychain") { saveKeys() }.frame(minHeight: 44).disabled(
                !keysLoaded)
              Text(keyStatus).font(.caption).foregroundStyle(.secondary)
            }
          }
          .textFieldStyle(.roundedBorder)
          .padding(gap)
        }
        .disabled(session.running)
        HStack(spacing: gap) {
          Button("Start") { start() }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(session.running || !canStart)
            .frame(minWidth: 72, minHeight: 44)
          Button("Stop") { session.stop() }
            .disabled(!session.running || session.stopping)
            .frame(minWidth: 72, minHeight: 44)
          if session.running { ProgressView().controlSize(.small) }
          Text(session.status).font(.callout).accessibilityLabel(
            "Session status: \(session.status)")
        }
        Text("Events · callback sequence and elapsed time").font(.headline)
        ScrollView([.horizontal, .vertical]) {
          Text(
            session.lines.isEmpty
              ? "Events appear here when a run starts." : session.lines.joined(separator: "\n")
          )
          .font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .topLeading)
          .padding(gap)
        }
        .background(.background)
        .accessibilityLabel("Caption event log")
        .frame(height: 200)
        Text(
          "WAV audio is sent to Deepgram. Translation sends transcript text to the configured LLM service. The log keeps the latest 1,000 events."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      .padding(gap * 2)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(minWidth: 680, minHeight: 650)
    .fileImporter(isPresented: $selectingFile, allowedContentTypes: [.wav]) { result in
      switch result {
      case .success(let url): wavURL = url
      case .failure(let error): keyStatus = error.localizedDescription
      }
    }
    .onAppear {
      do {
        let savedDeepgram = try Keychain.read("deepgram")
        let savedLLM = try Keychain.read("llm")
        deepgramKey = savedDeepgram
        llmKey = savedLLM
        keysLoaded = true
      } catch {
        keysLoaded = false
        keyStatus = "\(error.localizedDescription) Restart the app to retry."
      }
    }
    .onDisappear { session.stop() }
  }

  @discardableResult
  private func saveKeys() -> Bool {
    guard keysLoaded else {
      keyStatus = "Keys were not loaded. Restart the app to retry."
      return false
    }
    do {
      deepgramKey = trimmed(deepgramKey)
      llmKey = trimmed(llmKey)
      try Keychain.save(deepgramKey, account: "deepgram")
      try Keychain.save(llmKey, account: "llm")
      keyStatus = "Keys saved."
      return true
    } catch {
      keyStatus = error.localizedDescription
      return false
    }
  }

  private func start() {
    guard let wavURL, saveKeys() else { return }
    let settings = EngineSettings(
      srcLang: trimmed(sourceLanguage), dstLang: translating ? trimmed(targetLanguage) : nil,
      asrApiKey: deepgramKey, asrModel: trimmed(asrModel), llmApiKey: llmKey,
      llmBaseUrl: trimmed(llmBaseURL), llmTentativeModel: trimmed(tentativeModel),
      llmFinalModel: trimmed(finalModel),
      llmReasoningEffort: trimmed(reasoningEffort).isEmpty ? nil : trimmed(reasoningEffort),
      translatePartials: translatePartials)
    session.start(url: wavURL, settings: settings)
  }
}
