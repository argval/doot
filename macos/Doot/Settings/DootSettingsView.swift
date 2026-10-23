import AppKit
import SwiftUI

/// Lists the destination app's settings and the terms used by sidebar search.
private enum SettingsPage: String, CaseIterable, Identifiable {
    case setup = "Setup", general = "General", captions = "Captions"
    case connection = "Connection", about = "About"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .setup: "key.fill"
        case .general: "gearshape"
        case .captions: "captions.bubble.fill"
        case .connection: "waveform.path.ecg"
        case .about: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .setup: .yellow
        case .general: .gray
        case .captions: DootStyle.accent
        case .connection: .orange
        case .about: .blue
        }
    }

    /// Matches page names and the controls that appear on each page.
    func matches(_ query: String) -> Bool {
        let terms: String = switch self {
        case .setup: "Deepgram LLM API key Keychain language translation model base URL reasoning partial glossary segment audio permission"
        case .general: "overlay show hide click-through position size reset"
        case .captions: "appearance preview transparency opacity font text size original speech"
        case .connection: "Core Audio capture status failure notice delay latency events log"
        case .about: "Doot version SwiftUI AppKit Rust"
        }
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
            "\(rawValue) \(terms)".localizedCaseInsensitiveContains(String($0))
        }
    }
}

/// Presents native settings for the overlay and the current capture configuration.
@MainActor
struct DootSettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var page: SettingsPage? = .setup
    @State private var search = ""

    private var pages: [SettingsPage] {
        SettingsPage.allCases.filter { $0.matches(search) }
    }

    private var overlayFill: Double {
        OverlayAppearance.fill(
            idleOpacity: model.preferences.idleOpacity, revealed: false,
            reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased
        )
    }

    var body: some View {
        NavigationSplitView {
            List(pages, selection: $page) { item in
                Label {
                    Text(item.rawValue)
                } icon: {
                    Image(systemName: item.symbol).foregroundStyle(item.color)
                }
                .tag(item)
            }
            .listStyle(.sidebar)
            .searchable(text: $search, prompt: "Search Settings")
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
        } detail: {
            VStack(spacing: 0) {
                if pages.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    content
                }
                if let message = model.message {
                    HStack(alignment: .top, spacing: 12) {
                        Text(message).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button { model.message = nil } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss message")
                    }
                    .padding()
                    .background(.quaternary.opacity(0.3))
                }
            }
            .navigationTitle((page ?? .setup).rawValue)
        }
        .tint(DootStyle.accent)
        .preferredColorScheme(.dark)
        .frame(minWidth: 760, minHeight: 520)
        .onChange(of: search) { _, query in
            if page?.matches(query) != true { page = pages.first }
        }
    }

    @ViewBuilder private var content: some View {
        switch page ?? .setup {
        case .setup:
            SetupView(model: model)
        case .general:
            Form {
                Section("Overlay") {
                    Button(model.overlayVisible ? "Hide Overlay" : "Show Overlay", action: model.toggleOverlay)
                    Toggle("Click-through", isOn: Binding(
                        get: { model.clickThrough },
                        set: { enabled in
                            if enabled != model.clickThrough { model.toggleClickThrough() }
                        }
                    ))
                    Text("Use the menu bar to unlock a click-through overlay. Hiding the overlay does not stop capture.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Reset Position and Size", action: model.resetOverlay)
                }
            }
            .formStyle(.grouped)
        case .captions:
            captions
        case .connection:
            connection
        case .about:
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "captions.bubble.fill")
                            .font(.system(size: 44)).foregroundStyle(DootStyle.accent)
                        Text("Doot Native").font(.largeTitle.bold())
                        Text("Live captions for your Mac.").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1")
                    Text("SwiftUI and AppKit, with Core Audio capture and a Rust caption engine.")
                    Text("Keys are stored in this app's Keychain accounts.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
    }

    private var captions: some View {
        Form {
            Section("Appearance") {
                HStack(alignment: .center, spacing: 10) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(DootStyle.accent).frame(width: 3, height: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("The latest caption stays in view.")
                            .font(.system(size: model.preferences.fontSize, weight: .medium))
                            .lineLimit(1)
                        if model.preferences.showOriginalText {
                            Text("ಕನ್ನಡ · 日本語 · العربية")
                                .font(.system(size: model.preferences.fontSize * 0.7))
                                .foregroundStyle(DootStyle.ink.opacity(0.6))
                                .lineLimit(1)
                        }
                    }
                }
                .foregroundStyle(DootStyle.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 72, maxHeight: 88, alignment: .leading)
                .background(OverlayGlass(fill: overlayFill))
                .clipShape(RoundedRectangle(cornerRadius: CGFloat(OverlayMetrics.cornerRadius), style: .continuous))
                .background(Color.gray.opacity(0.25), in: RoundedRectangle(cornerRadius: CGFloat(OverlayMetrics.cornerRadius), style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Caption appearance preview")

                HStack {
                    Text("Transparency")
                    Spacer(minLength: 20)
                    HStack(spacing: 6) {
                        Text("Opaque").font(.caption).foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { OverlayAppearance.transparencySliderPosition(idleOpacity: model.preferences.idleOpacity) },
                            set: { value in
                                model.updatePreferences { $0.idleOpacity = OverlayAppearance.idleOpacity(sliderPosition: value) }
                            }
                        ), in: 0...1)
                        .accessibilityLabel("Overlay transparency")
                        .accessibilityValue("\(OverlayAppearance.transparencyPercent(idleOpacity: model.preferences.idleOpacity)) percent")
                        Text("Clear").font(.caption).foregroundStyle(.secondary)
                        Text("\(OverlayAppearance.transparencyPercent(idleOpacity: model.preferences.idleOpacity))%")
                            .monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                    .frame(width: 280)
                }
                HStack {
                    Text("Text size")
                    Spacer(minLength: 20)
                    HStack(spacing: 8) {
                        Slider(value: preference(\.fontSize), in: 18...40, step: 1)
                            .accessibilityLabel("Caption text size")
                        Text("\(Int(model.preferences.fontSize)) pt")
                            .monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                    .frame(width: 280)
                }
                Toggle("Show original speech below translations", isOn: preference(\.showOriginalText))
                Text("The preview uses the current overlay appearance. macOS accessibility settings can make the background opaque.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var connection: some View {
        Form {
            Section("This Mac") {
                LabeledContent("Capture backend", value: "Core Audio process tap")
                LabeledContent("Speech service", value: "Deepgram")
                LabeledContent("Capture", value: model.snapshot.phase.rawValue.capitalized)
                LabeledContent("First source delay", value: firstSourceDelay)
                Text("The delay starts at the first audible captured sample and ends when the first source text arrives.")
                    .font(.caption).foregroundStyle(.secondary)
                if let failure = model.snapshot.banner {
                    Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(DootStyle.warning).textSelection(.enabled)
                }
                if let notice = model.snapshot.notice {
                    Text(notice).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Button(model.captureLabel, action: model.toggleCapture)
                    .disabled(model.snapshot.phase == .stopping || model.quitting)
            }
            Section("Audio access") {
                Text("macOS requests system audio recording access when capture starts. The microphone is not used. Silence alone does not prove access is denied: nothing may be playing. If speech is playing and only silence arrives, check Doot under Screen & System Audio Recording, then start again.")
                    .foregroundStyle(.secondary)
                Button("Open Audio Permissions", action: model.openAudioPermissions)
            }
            Section("Events") {
                if model.eventLog.isEmpty {
                    Text("Events appear here when capture starts.").foregroundStyle(.secondary)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Text(model.eventLog.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(height: 200)
                    .accessibilityLabel("Caption event log")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var firstSourceDelay: String {
        guard let delay = model.firstSourceDelayMilliseconds else { return "No sample yet" }
        return String(format: "%.2f s", delay / 1_000)
    }

    /// Routes edits through the model so preferences can be normalized and saved.
    private func preference<Value>(_ keyPath: WritableKeyPath<CaptionPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.preferences[keyPath: keyPath] }, set: { value in
            model.updatePreferences { $0[keyPath: keyPath] = value }
        })
    }
}

/// Edits keys and next-session settings without contacting either provider.
@MainActor
private struct SetupView: View {
    @ObservedObject var model: AppModel
    @State private var sourceLanguageOpen = false
    @State private var targetLanguageOpen = false
    @State private var checkedSetup = false

    var body: some View {
        Form {
            Section {
                SecureField("Deepgram API key", text: $model.deepgramKey)
                    .textContentType(.password).privacySensitive()
                    .disabled(!model.keysLoaded)
                SecureField("LLM API key", text: $model.llmKey)
                    .textContentType(.password).privacySensitive()
                    .disabled(!model.keysLoaded)
                HStack {
                    Button("Save Keys to Keychain") { _ = model.saveKeys() }
                        .disabled(!model.keysLoaded)
                    if !model.keysLoaded {
                        Button("Retry Loading Keys", action: model.loadKeys)
                    }
                }
                if !model.keyStatus.isEmpty {
                    Text(model.keyStatus).font(.callout).textSelection(.enabled)
                }
                if !model.keysLoaded {
                    Label("Load saved keys before editing or saving them.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DootStyle.warning)
                }
            } header: {
                Text("Provider keys")
            } footer: {
                Text("Deepgram receives system audio during capture. Translation sends transcript text to your configured LLM service. Provider usage may be billed to your account.")
            }
            .disabled(model.languagesLocked)

            Section("Your captions") {
                LabeledContent("Source language") {
                    OverlayLanguagePicker(
                        selection: model.preferences.sourceLanguage, allowingAuto: true, sourceOnly: true,
                        help: "Source language", disabled: model.languagesLocked,
                        isOpen: $sourceLanguageOpen
                    ) { value in model.updatePreferences { $0.sourceLanguage = value } }
                }
                Toggle("Translate captions", isOn: preference(\.translateEnabled))
                LabeledContent("Target language") {
                    OverlayLanguagePicker(
                        selection: model.preferences.targetLanguage, allowingAuto: false,
                        help: "Target language", disabled: model.languagesLocked || !model.preferences.translateEnabled,
                        isOpen: $targetLanguageOpen
                    ) { value in model.updatePreferences { $0.targetLanguage = value } }
                }
                TextField("ASR model", text: preference(\.asrModel), prompt: Text("nova-3"))
                Text("ASR is speech recognition. Language and provider changes apply to the next capture.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Multilingual uses the model's limited code-switching support. Other language choices depend on the ASR model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.languagesLocked)

            Section("Translation") {
                TextField("LLM base URL", text: preference(\.llmBaseURL))
                TextField("Tentative model", text: preference(\.tentativeModel))
                TextField("Final model", text: preference(\.finalModel))
                TextField("Reasoning effort", text: preference(\.reasoningEffort), prompt: Text("Optional"))
                Toggle("Translate partial transcripts", isOn: preference(\.translatePartials))
                Text("The tentative model translates unfinished speech. The final model translates completed segments. Leave reasoning effort blank to use the service default.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.languagesLocked || !model.preferences.translateEnabled)

            Section("Segmentation and glossary") {
                Stepper("Maximum segment: \(segmentSeconds.wrappedValue) seconds", value: segmentSeconds, in: 1...60)
                Text("Glossary").font(.headline)
                TextEditor(text: preference(\.glossary))
                    .font(.body)
                    .frame(minHeight: 100)
                    .accessibilityLabel("Glossary")
                Text("Add names and terms for translation, up to 16 KB. The maximum segment length is between 1 and 60 seconds.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(model.languagesLocked)

            Section {
                HStack {
                    Button("Check Setup") { checkedSetup = true }
                    Button(model.overlayVisible ? "Hide Overlay" : "Show Overlay", action: model.toggleOverlay)
                }
                if checkedSetup {
                    Label(
                        setupIssues.isEmpty ? "Required fields are filled in." : setupIssues.joined(separator: " "),
                        systemImage: setupIssues.isEmpty ? "checkmark.circle" : "exclamationmark.triangle"
                    )
                    .foregroundStyle(setupIssues.isEmpty ? DootStyle.accent : DootStyle.warning)
                }
                Text("This checks local fields only. It does not verify keys, models, service access, or audio permission.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Check configuration")
            }

            Section("System audio access") {
                Text("Doot uses Core Audio to capture audio playing on this Mac. macOS requests audio recording access when capture starts. The microphone is not used.")
                    .foregroundStyle(.secondary)
                Button("Open Audio Permissions", action: model.openAudioPermissions)
                Button(model.captureLabel, action: model.toggleCapture)
                    .disabled(model.snapshot.phase == .stopping || model.quitting
                              || (!model.languagesLocked && !setupIssues.isEmpty))
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.languagesLocked) { _, locked in
            if locked { sourceLanguageOpen = false; targetLanguageOpen = false }
        }
    }

    private var segmentSeconds: Binding<Int> {
        Binding(get: { min(60, max(1, Int(model.preferences.maxSegmentMs / 1_000))) }, set: { seconds in
            model.updatePreferences { $0.maxSegmentMs = UInt32(min(60, max(1, seconds))) * 1_000 }
        })
    }

    private var setupIssues: [String] {
        var issues: [String] = []
        if !model.keysLoaded { issues.append("Load saved keys.") }
        if model.deepgramKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("Enter a Deepgram key.")
        }
        if model.preferences.sourceLanguage.isEmpty { issues.append("Choose a source language.") }
        if model.preferences.asrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("Enter an ASR model.")
        }
        if model.preferences.translateEnabled {
            if model.llmKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Enter an LLM key.")
            }
            if model.preferences.targetLanguage.isEmpty { issues.append("Choose a target language.") }
            let url = URL(string: model.preferences.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines))
            let local = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url?.host ?? "")
            if url?.host == nil || !(url?.scheme == "https" || (url?.scheme == "http" && local))
                || url?.user != nil || url?.password != nil || url?.query != nil || url?.fragment != nil {
                issues.append("Enter an HTTPS LLM URL, or HTTP on localhost, without credentials, query, or fragment.")
            }
            if model.preferences.tentativeModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Enter a tentative model.")
            }
            if model.preferences.finalModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Enter a final model.")
            }
        }
        if model.preferences.glossary.utf8.count > 16_384 { issues.append("Keep the glossary within 16 KB.") }
        return issues
    }

    /// Sends each field edit through the shared preference update path.
    private func preference<Value>(_ keyPath: WritableKeyPath<CaptionPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.preferences[keyPath: keyPath] }, set: { value in
            model.updatePreferences { $0[keyPath: keyPath] = value }
        })
    }
}
