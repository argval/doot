import SwiftUI
@preconcurrency import Translation

/// Checks never download. Only the button moves ready/failed → downloading → ready/failed.
@available(macOS 26, *)
struct AppleLanguageSettings: View {
  @ObservedObject var model: AppModel
  private enum State {
    case checking, ready(AppleLanguageReport), downloading(AppleLanguageReport), failed(String)
  }
  @State private var state = State.checking
  @State private var configuration: TranslationSession.Configuration?
  @State private var download: Task<Void, Never>?
  @State private var request = UUID()

  private var source: String { model.preferences.sourceLanguage }
  private var target: String? { model.preferences.translates ? model.preferences.targetLanguage : nil }
  private var selection: String { "\(source):\(target ?? "")" }
  private var busy: Bool {
    switch state { case .checking, .downloading: true; default: false }
  }

  var body: some View {
    Group {
      if source == "auto" {
        Label("Choose a speech language. Apple cannot detect it automatically.", systemImage: "exclamationmark.triangle")
          .foregroundStyle(DootStyle.warning)
      } else {
        switch state {
        case .checking: ProgressView("Checking Apple languages…")
        case .ready(let report), .downloading(let report):
          LabeledContent("Speech language", value: label(report.speech))
          if let translation = report.translation {
            LabeledContent("Translation pair", value: label(translation))
          }
          if case .downloading = state { ProgressView("Downloading Apple languages…") }
        case .failed(let message):
          Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(DootStyle.warning)
            .textSelection(.enabled)
          Button("Check Again") { Task { await refresh() } }
            .frame(minHeight: 44)
        }
        Button("Download Apple Languages", action: prepare)
          .frame(minHeight: 44)
          .accessibilityLabel("Download selected Apple speech and translation languages")
          .disabled(model.languagesLocked || busy || !needsDownload)
      }
      Text("Audio and text stay on this Mac. Capture never downloads languages or switches to Gemini. Apple manages language downloads in system storage.")
        .font(.caption).foregroundStyle(.secondary)
    }
    .task(id: selection) {
      cancelDownload()
      await model.refreshAppleChoices()
      await refresh()
    }
    .translationTask(configuration) { session in
      let id = request
      do {
        try await AppleLanguages.downloadTranslation(using: session)
        guard id == request, !Task.isCancelled else { return }
        await refresh()
        configuration = nil
      } catch {
        guard id == request, !Task.isCancelled else { return }
        configuration = nil
        state = .failed(error.localizedDescription)
      }
    }
    .onChange(of: model.languagesLocked) { _, locked in
      if locked { cancelDownload() }
    }
    .onDisappear { cancelDownload() }
  }

  private var needsDownload: Bool {
    if case .ready(let report) = state { return report.needsDownload && report.speech != .unsupported && report.translation != .unsupported }
    return false
  }

  private func label(_ availability: AppleLanguages.Availability) -> String {
    switch availability { case .installed: "Installed"; case .supported: "Needs download"; case .unsupported: "Not supported" }
  }

  private func refresh() async {
    let id = request
    state = .checking
    guard source != "auto" else { return }
    do {
      let report = try await AppleRoute.report(source: source, target: target)
      guard id == request, !Task.isCancelled else { return }
      state = .ready(report)
    } catch {
      guard id == request, !Task.isCancelled else { return }
      state = .failed(error.localizedDescription)
    }
  }

  private func prepare() {
    guard !model.languagesLocked, case .ready(let report) = state, needsDownload else { return }
    let id = UUID(), source = source, target = target
    request = id
    state = .downloading(report)
    download = Task {
      do {
        if report.speech == .supported { try await AppleLanguages.downloadSpeech(source) }
        try Task.checkCancellation()
        guard request == id, !model.languagesLocked else { return }
        if report.translation == .supported, let target {
          configuration = try AppleLanguages.translationDownloadConfiguration(source: source, target: target)
        } else { await refresh() }
      } catch {
        guard request == id, !Task.isCancelled else { return }
        state = .failed(error.localizedDescription)
      }
    }
  }

  private func cancelDownload() {
    request = UUID()
    download?.cancel()
    download = nil
    configuration = nil
    if case .downloading = state { state = .failed("Download interrupted. Check the languages again.") }
  }
}
