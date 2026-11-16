import AppKit
import SwiftUI

/// Lists the destination app's settings and the terms used by sidebar search.
enum SettingsPage: String, CaseIterable, Identifiable {
    case setup = "Setup", general = "General", captions = "Captions"
    case history = "History", connection = "Connection", about = "About"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .setup: "key.fill"
        case .general: "gearshape"
        case .captions: "captions.bubble.fill"
        case .history: "clock.arrow.circlepath"
        case .connection: "waveform.path.ecg"
        case .about: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .setup: .yellow
        case .general: .gray
        case .captions: DootStyle.accent
        case .history: .teal
        case .connection: .orange
        case .about: .blue
        }
    }

    /// Matches page names and the controls that appear on each page.
    func matches(_ query: String) -> Bool {
        let terms: String = switch self {
        case .setup: "Preview sample captions demo try Gemini Apple on-device experimental speech download languages API key Keychain language auto detect translate translation target what's playing hint show match names spelling glossary terms list known names Google Search check names grounding cost audio permission privacy billing advanced model names Live Translate Transcribe Live audio source system audio one app only Chrome Safari microphone mic room in person"
        case .general: "overlay show hide click-through position size reset"
        case .captions: "appearance preview transparency opacity font text size original speech late behind lag delay note sound cues applause laughter music experimental speaker colours colors voices download model remove"
        case .history: "saved sessions transcript captions save keep retention days delete old search rename copy export txt srt vtt webvtt json import file audio video subtitles cancel"
        case .connection: "Core Audio capture status failure notice delay latency lag p50 p95 median events log usage sent minutes month cost estimate price pause after limit session silence gate billing"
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

    init(model: AppModel, page: SettingsPage = .setup) {
        self.model = model
        _page = State(initialValue: page)
    }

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
        .onChange(of: model.settingsPage) { _, destination in
            guard page != destination else { return }
            search = ""
            page = destination
        }
        .onChange(of: page) { _, destination in
            if let destination { model.settingsPage = destination }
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
        case .history:
            HistoryView(model: model, saveHistory: preference(\.saveHistory))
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
                    Text("The Gemini key is stored in this app's Keychain account.")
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
                Toggle("Show a note when captions are late", isOn: preference(\.lateCaptionNote))
                Text("Live captures only. The note shows when new captions start about 3 s or more after the sound. Music before speech can make the number too high.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Sound cues") {
                Toggle("Caption applause, laughter, and music", isOn: preference(\.soundCues))
                    .frame(minHeight: 44)
                    .accessibilityLabel("Caption applause, laughter, and music")
                Text("Runs on this Mac. Experimental: it can be wrong on mixed audio. Applies to the next capture.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Speakers") {
                SpeakerSettings(model: model)
            }
        }
        .formStyle(.grouped)
    }

    private var connection: some View {
        Form {
            Section("This Mac") {
                LabeledContent("Capture backend", value: model.preferences.audioSource == .microphone
                               ? "Microphone · AVAudioEngine" : "Core Audio process tap")
                LabeledContent("Speech service", value: model.activeRoute.label)
                LabeledContent("Capture", value: model.snapshot.phase.rawValue.capitalized)
                LabeledContent("Caption lag", value: model.captionLag.text)
                Text("Caption lag is the time from a sound that starts after a short pause to the first text of the next new caption. It uses the latest 40 samples. It does not detect speech. Music before speech makes it too high.")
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
            Section {
                LabeledContent("Sent this session", value: usageText(model.onDevice ? 0 : model.sessionSentSeconds))
                LabeledContent("Sent this month", value: usageText(model.monthSentSeconds))
                if model.onDevice {
                    Text("On-device: no audio is sent or billed. The monthly total does not grow. The session limit and silence gate apply only to cloud services.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Group {
                Picker("Pause after", selection: preference(\.sessionLimitMinutes)) {
                    Text("Off").tag(0)
                    ForEach(SessionLimit.choices.dropFirst(), id: \.self) { Text("\($0) minutes").tag($0) }
                }
                Text("Pauses the capture when this much audio has been sent. Resume allows the same time again. Applies to the next capture.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Stop sending audio during silence", isOn: preference(\.silenceGate))
                Text("The cloud service bills the audio that is sent. Captions resume when sound returns. Applies to the next capture.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Cost per minute") {
                    TextField("Cost per minute", value: preference(\.costPerMinute), format: .number, prompt: Text("Not set"))
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 100)
                }
                Text("Optional. Enter the price from your Google bill, in your own currency. Doot does not know the price. The cost shown is an estimate: minutes sent times this number.")
                    .font(.caption).foregroundStyle(.secondary)
                }
                .disabled(model.onDevice)
            } header: {
                Text("Usage")
            }
            Section("Audio access") {
                if model.preferences.audioSource == .microphone {
                    Text("macOS asks for microphone access when capture starts. If only silence arrives, check the input in System Settings → Sound and Doot under Privacy & Security → Microphone, then start again.")
                        .foregroundStyle(.secondary)
                    Button("Open Microphone Permissions", action: model.openMicrophonePermissions)
                } else {
                    Text("macOS requests system audio recording access when capture starts. The microphone is not used. Silence alone does not prove access is denied: nothing may be playing. If speech is playing and only silence arrives, check Doot under Screen & System Audio Recording, then start again.")
                        .foregroundStyle(.secondary)
                    Button("Open Audio Permissions", action: model.openAudioPermissions)
                }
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

    /// Sent time, plus an estimated cost when the user entered a price.
    private func usageText(_ seconds: Double) -> String {
        let time = UsageFormat.duration(seconds)
        guard let cost = UsageFormat.estimate(seconds: seconds, costPerMinute: model.preferences.costPerMinute) else { return time }
        return "\(time) · estimated cost \(cost)"
    }

    /// Routes edits through the model so preferences can be normalized and saved.
    private func preference<Value>(_ keyPath: WritableKeyPath<CaptionPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.preferences[keyPath: keyPath] }, set: { value in
            model.updatePreferences { $0[keyPath: keyPath] = value }
        })
    }
}

/// Edits the keys and next-session settings without contacting a service.
@MainActor
struct SetupView: View {
    @ObservedObject var model: AppModel
    @State private var sourceLanguageOpen = false
    @State private var targetLanguageOpen = false
    @State private var checkedSetup = false
    @State var advancedExpanded = false
    /// Apps that play audio now. Read when the page appears.
    @State private var playingApps: Result<[AudioSource], Error> = .success([])

    var body: some View {
        Form {
            if model.preferences.speechRoute.isCloud {
            Section {
                if model.preferences.speechRoute == .sarvam {
                    SecureField("Sarvam API key", text: $model.sarvamKey)
                        .textContentType(.password).privacySensitive()
                        .disabled(!model.loadedKeys.contains("sarvam"))
                }
                if model.preferences.speechRoute == .openai {
                    SecureField("OpenAI API key", text: $model.openaiKey)
                        .textContentType(.password).privacySensitive()
                        .disabled(!model.loadedKeys.contains("openai"))
                }
                SecureField(model.preferences.speechRoute == .gemini ? "Gemini API key" : "Gemini API key (optional, for names)",
                            text: $model.geminiKey)
                    .textContentType(.password).privacySensitive()
                    .disabled(!model.loadedKeys.contains("gemini"))
                HStack {
                    Button("Save Keys to Keychain") { _ = model.saveKeys() }
                        .disabled(!model.keysLoaded)
                    if !model.keysLoaded {
                        Button("Retry Loading Key", action: model.loadKeys)
                    }
                }
                if !model.keyStatus.isEmpty {
                    Text(model.keyStatus).font(.callout).textSelection(.enabled)
                }
                if !model.keysLoaded {
                    Label("Load the saved key before editing or saving it.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DootStyle.warning)
                }
            } header: {
                Text(model.preferences.speechRoute.label)
            } footer: {
                Text(keyFooter)
            }
            .disabled(model.languagesLocked)
            }

            Section("Your captions") {
                LabeledContent("Source language") {
                    OverlayLanguagePicker(
                        selection: model.preferences.sourceLanguage, allowingAuto: true, transcribing: !model.preferences.translates,
                        choices: model.languageChoices(source: true),
                        help: "Source language", disabled: model.languagesLocked,
                        isOpen: $sourceLanguageOpen
                    ) { value in model.updatePreferences { $0.sourceLanguage = value } }
                }
                Toggle("Translate captions", isOn: preference(\.translateEnabled))
                LabeledContent("Target language") {
                    OverlayLanguagePicker(
                        selection: model.preferences.targetLanguage, allowingAuto: false,
                        choices: model.languageChoices(source: false),
                        help: "Target language", disabled: model.languagesLocked || !model.preferences.translateEnabled,
                        isOpen: $targetLanguageOpen
                    ) { value in model.updatePreferences { $0.targetLanguage = value } }
                }
                Text(model.preferences.speechRoute == .apple
                     ? "Choose a supported speech language. Language changes apply to the next capture."
                     : "Language changes apply to the next capture. Auto detect lets the service pick the spoken language.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.preferences.speechRoute == .apple, model.preferences.sourceLanguage == "auto" {
                    Label("Choose a speech language. Apple cannot detect it automatically.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DootStyle.warning)
                }
            }
            .disabled(model.languagesLocked)

            if model.preferences.speechRoute.isCloud {
            Section {
                TextField("What's playing? (optional)", text: preference(\.contextHint), prompt: Text("Doot guesses this from the captions"))
                    .accessibilityHint("Optional. Type a show or match name only when Doot guesses it wrong.")
                TextField("Names and terms", text: preference(\.glossaryText), prompt: Text("Kylian Mbappé, Vinícius Júnior"), axis: .vertical)
                    .lineLimit(2...5)
                    .accessibilityHint("One name or term per line, or separate them with commas.")
                Toggle("Learn names from captions", isOn: preference(\.learnNames))
                    .accessibilityHint("Gemini reads recent captions to find the show and fix the spelling of names.")
                Toggle("Use Google Search for name lists", isOn: preference(\.nameSearch))
                    .disabled(!nameLearningOn)
                    .accessibilityHint("Name lists come from Google Search instead of Gemini alone. This costs extra.")
                Text("When Doot knows what is playing, Gemini lists the names likely to be said, such as both squads or the main cast, so they are right from the start. With this on, Gemini checks the list with Google Search, which finds recent changes. It costs extra on your Google account. If Google refuses the search, Doot goes on without it. Needs name learning.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Spelling help")
            } footer: {
                Text(spellingFooter)
            }
            .disabled(model.languagesLocked)
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $advancedExpanded) {
                    Picker("Speech", selection: preference(\.speechRoute)) {
                        Text(SpeechRoute.gemini.label).tag(SpeechRoute.gemini)
                        Text(SpeechRoute.sarvam.label).tag(SpeechRoute.sarvam)
                        Text(SpeechRoute.openai.label).tag(SpeechRoute.openai)
                        Text(SpeechRoute.apple.label).tag(SpeechRoute.apple)
                            .disabled(!SpeechRoute.appleAvailable)
                    }
                    .accessibilityLabel("Speech route")
                    .frame(minHeight: 44)
                    if !SpeechRoute.appleAvailable {
                        Text("Apple captions need macOS 26 or later.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.preferences.speechRoute == .apple {
                        if #available(macOS 26, *) { AppleLanguageSettings(model: model) }
                    } else if model.preferences.speechRoute == .gemini {
                    TextField("Live Translate model", text: preference(\.liveTranslateModel), prompt: Text("Default"))
                    TextField("Transcribe Live model", text: preference(\.transcribeModel), prompt: Text("Default"))
                    Text("Preview model names change. Leave these empty unless Google renames a model. Doot uses the Live Translate field when translation is on, and the Transcribe Live field when it is off. Applies to the next capture.")
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(model.languagesLocked)

            Section {
                Button(model.snapshot.phase == .demo ? "Stop Preview" : "Preview Sample Captions", action: model.toggleDemo)
                    .disabled(model.snapshot.phase.isActive || model.quitting)
                    .accessibilityHint("Shows sample captions in the overlay. No audio is captured and nothing is saved.")
            } header: {
                Text("Try the overlay")
            } footer: {
                Text("Plays a short sample in the overlay. It needs no key and no audio access. It follows the translation setting.")
            }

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
                Text("This checks local fields only. It does not verify the key, service access, or audio permission.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Check configuration")
            }

            Section("Audio") {
                Picker("Audio source", selection: preference(\.audioSource)) {
                    Text(AudioSource.systemAudio.label).tag(AudioSource.systemAudio)
                    Text(AudioSource.microphone.label).tag(AudioSource.microphone)
                    if !appChoices.isEmpty {
                        Divider()
                        ForEach(appChoices, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                .accessibilityLabel("Audio source")
                .frame(minHeight: 44)
                .disabled(model.languagesLocked)
                switch playingApps {
                case .failure(let error):
                    Label("Could not list the apps that play audio. \(error.localizedDescription)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DootStyle.warning)
                case .success(let apps) where apps.isEmpty:
                    Text("Apps appear in this list after they play sound. Play something, then open this page again.")
                        .font(.caption).foregroundStyle(.secondary)
                case .success(let apps):
                    if case .app(let id, let name) = model.preferences.audioSource,
                       !apps.contains(where: { if case .app(id, _) = $0 { return true } else { return false } }) {
                        Text("\(name) is not playing audio now. Play something in it before you start.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(sourceText).foregroundStyle(.secondary)
                if model.preferences.audioSource == .microphone {
                    Button("Open Microphone Permissions", action: model.openMicrophonePermissions)
                } else {
                    Button("Open Audio Permissions", action: model.openAudioPermissions)
                }
                Button(model.captureLabel, action: model.toggleCapture)
                    .disabled(model.snapshot.phase == .stopping || model.quitting
                              || (!model.languagesLocked && !setupIssues.isEmpty))
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.languagesLocked) { _, locked in
            if locked { sourceLanguageOpen = false; targetLanguageOpen = false }
        }
        .onChange(of: model.preferences.speechRoute) { _, route in
            sourceLanguageOpen = false
            targetLanguageOpen = false
            if route.isCloud, !model.keysLoaded { model.loadKeys() }
        }
        .task {
            playingApps = Result { try AppAudio.playingSources() }
            await model.refreshAppleChoices()
        }
    }

    /// Running apps with audio, plus the saved app when it is not running.
    private var appChoices: [AudioSource] {
        AudioSource.appChoices(playing: (try? playingApps.get()) ?? [], keeping: model.preferences.audioSource)
    }

    /// Says what the chosen source captures and where its audio goes.
    private var sourceText: String {
        switch model.preferences.audioSource {
        case .systemAudio:
            return "Doot uses Core Audio to capture audio playing on this Mac. macOS requests audio recording access when capture starts. The microphone is not used. Applies to the next capture. File imports ignore it."
        case .app(_, let name):
            return "Doot captures only the audio that \(name) plays. Other apps stay out of the captions. macOS requests audio recording access when capture starts. The microphone is not used. Applies to the next capture. File imports ignore it."
        case .microphone:
            return "Doot records the default microphone, for speech in the same room. The microphone audio goes to the chosen speech service. macOS asks for microphone access when capture starts. Applies to the next capture. File imports ignore it."
        }
    }

    /// Says which service receives the audio and which account pays for it.
    private var keyFooter: String {
        let sent = model.preferences.audioSource.sentAudio
        switch model.preferences.speechRoute {
        case .sarvam:
            return "Sarvam receives \(sent) during capture. Usage is billed to your Sarvam account. Translation into English uses Saaras; other targets use Sarvam text translation."
        case .openai:
            return "OpenAI receives \(sent) during capture. Usage is billed to your OpenAI account. Doot uses OpenAI's default models."
        case .gemini, .apple:
            return "Gemini receives \(sent) during capture. Usage is billed to your Google account."
        }
    }

    /// Name learning runs only when it is on and a Gemini key is set.
    private var nameLearningOn: Bool {
        model.preferences.learnNames && !model.geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Says what the hint, the glossary, and name learning do on this route, and what they send where.
    private var spellingFooter: String {
        let service = model.preferences.speechRoute.serviceName ?? "the speech service"
        let sentTo = model.preferences.speechRoute == .openai
            ? "OpenAI Realtime takes no spelling list, so on this route they help only through name learning with Gemini."
            : "Doot sends them to \(service), and to Gemini when name learning is on."
        let hint = "A show, film, or match name helps the service spell names. Names and terms are spellings that Doot always uses: one per line, or separated by commas. \(sentTo) It keeps up to 50 terms of 2 to 48 characters."
        guard model.preferences.learnNames else { return hint + " Applies to the next capture." }
        let noKey = !nameLearningOn
        let learning = noKey
            ? "Name learning needs a Gemini API key; without one it is off."
            : model.preferences.speechRoute != .gemini
                ? "Name learning sends recent caption text to Google (Gemini) and is billed to your Google account."
                : "Name learning sends recent caption text to Gemini, which is billed to your Google account."
        return "\(hint) \(learning) Applies to the next capture."
    }

    private var setupIssues: [String] {
        var issues: [String] = []
        if let service = model.preferences.speechRoute.serviceName {
            let key = switch model.preferences.speechRoute {
            case .sarvam: model.sarvamKey
            case .openai: model.openaiKey
            case .gemini, .apple: model.geminiKey
            }
            if !model.keysLoaded { issues.append("Load the saved keys.") }
            if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("Enter a \(service) API key.")
            }
        } else {
            if !SpeechRoute.appleAvailable { issues.append("Apple captions need macOS 26 or later.") }
            if model.preferences.sourceLanguage == "auto" { issues.append("Choose a speech language. Apple cannot detect it automatically.") }
        }
        if model.preferences.sourceLanguage.isEmpty { issues.append("Choose a source language.") }
        if model.preferences.translateEnabled && model.preferences.targetLanguage.isEmpty {
            issues.append("Choose a target language.")
        }
        return issues
    }

    /// Sends each field edit through the shared preference update path.
    private func preference<Value>(_ keyPath: WritableKeyPath<CaptionPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.preferences[keyPath: keyPath] }, set: { value in
            model.updatePreferences { $0[keyPath: keyPath] = value }
        })
    }
}
