import AppKit
import DootCore
import SwiftUI
import UniformTypeIdentifiers

/// Names exported files. The pattern is doot-YYYYMMDD-HHmm-<source>[-<target>].<ext>.
enum HistoryExport {
    static func fileName(for summary: HistorySummary, format: ExportFormat, timeZone: TimeZone = .current) -> String {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = timeZone
        stamp.dateFormat = "yyyyMMdd-HHmm"
        let date = Date(timeIntervalSince1970: Double(summary.startedAtMs) / 1_000)
        let languages = [summary.srcLang, summary.dstLang].compactMap { $0 }.joined(separator: "-")
        return "doot-\(stamp.string(from: date))-\(languages).\(fileExtension(format))"
    }

    static func fileExtension(_ format: ExportFormat) -> String {
        switch format {
        case .txt: "txt"
        case .srt: "srt"
        case .json: "json"
        case .vtt: "vtt"
        }
    }
}

/// Runs the blocking History file calls off the main actor and words their errors.
enum HistoryIO {
    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }

    static func message(for error: Error) -> String {
        switch error as? HistoryError {
        case .NotFound: "This session no longer exists. Refresh the list."
        case .Invalid(let message), .Storage(let message): message
        case nil: error.localizedDescription
        }
    }
}

private extension HistorySummary {
    /// The session name, or the start time when the session has no name.
    var displayName: String {
        title.isEmpty ? startedAt.formatted(date: .abbreviated, time: .shortened) : title
    }

    var startedAt: Date { Date(timeIntervalSince1970: Double(startedAtMs) / 1_000) }

    var languagePair: String {
        let source = CaptionLanguage(id: srcLang).label
        return dstLang.map { "\(source) → \(CaptionLanguage(id: $0).label)" } ?? "\(source) · transcript"
    }
}

/// Lists saved caption sessions and opens one to read, rename, copy, export, or delete it.
@MainActor
struct HistoryView: View {
    @ObservedObject var model: AppModel
    @Binding var saveHistory: Bool
    @State private var query = ""
    @State private var mediaLink = ""
    @State private var refresh = 0
    @State private var load = Load.loading
    @State private var selected: HistorySummary?
    /// A shorter retention period that waits for the user to confirm the deletion.
    @State private var pendingRetention: HistoryRetention?

    private enum Load {
        case loading, loaded([HistorySummary]), failed(String)

        var isLoaded: Bool {
            if case .loaded = self { return true }
            return false
        }
    }

    private struct LoadKey: Hashable {
        let query: String
        let refresh: Int
        let pruned: Int
    }

    var body: some View {
        Form {
            Section {
                Toggle("Save new caption sessions", isOn: $saveHistory)
                Picker("Keep sessions", selection: retention) {
                    ForEach(HistoryRetention.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if let error = model.historyPruneError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(DootStyle.warning).textSelection(.enabled)
                }
            } footer: {
                Text("Saving applies to the next capture. Old sessions are deleted when Doot starts and when you change the period. Sessions stay on this Mac in \(model.historyDirectory.path).")
                    .textSelection(.enabled)
            }
            Section("Import subtitles") {
                Button("Choose audio or video…", action: model.chooseMediaFile)
                    .disabled(model.snapshot.phase.isRunning || model.quitting)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Choose a local audio or video file to caption")
                HStack {
                    TextField("Media link", text: $mediaLink, prompt: Text("https://example.com/video.mp4"))
                        .labelsHidden()
                        .disabled(model.snapshot.phase.isRunning || model.quitting)
                        .onSubmit { model.beginURLImport(mediaLink) }
                        .accessibilityLabel("HTTPS link to an audio or video file")
                    Button("Make subtitles") { model.beginURLImport(mediaLink) }
                        .disabled(mediaLink.trimmingCharacters(in: .whitespaces).isEmpty
                                  || model.snapshot.phase.isRunning || model.quitting)
                        .frame(minHeight: 44)
                        .accessibilityLabel("Download the linked file and make subtitles")
                }
                if !saveHistory {
                    Text("Turn on Save new caption sessions before importing a file.")
                        .foregroundStyle(.secondary)
                    Button("Turn on History") { saveHistory = true }
                        .frame(minHeight: 44)
                        .accessibilityLabel("Save new caption sessions")
                }
                if let download = model.snapshot.download {
                    if let fraction = download.fraction {
                        ProgressView(value: fraction).accessibilityLabel("Download progress")
                    } else {
                        ProgressView().controlSize(.small).accessibilityLabel("Download progress")
                    }
                    Text(download.text).textSelection(.enabled)
                    Button("Cancel import", action: model.stop)
                        .frame(minHeight: 44).accessibilityLabel("Cancel download")
                }
                if let progress = model.snapshot.fileImport {
                    ProgressView(value: progress.fraction)
                        .accessibilityLabel("File import progress")
                    Text(progress.text).textSelection(.enabled)
                    if model.snapshot.phase.isPaused {
                        Text(model.snapshot.pauseReason ?? "Import paused. The file waits until you resume.")
                            .foregroundStyle(.secondary)
                    } else if model.snapshot.phase == .preparingImport {
                        Text("Preparing the file…").foregroundStyle(.secondary)
                    } else if model.snapshot.phase == .finishingImport {
                        Text("Finishing the last captions…").foregroundStyle(.secondary)
                    }
                    HStack {
                        if let label = model.pauseLabel {
                            Button(label, action: model.togglePause)
                                .frame(minHeight: 44).accessibilityLabel(label)
                        }
                        Button("Cancel import", action: model.stop)
                            .disabled(model.snapshot.phase == .stopping)
                            .frame(minHeight: 44).accessibilityLabel("Cancel file import")
                    }
                }
                if let failure = model.snapshot.failure {
                    Text(failure.message).foregroundStyle(DootStyle.warning).textSelection(.enabled)
                }
                Text("Choose a local file, or paste a direct HTTPS link to one file of up to 512 MB. Doot downloads it first, and links that redirect are refused. Import uses the languages and speech route in Setup. Gemini and Sarvam take as long as the file and bill the audio. Apple runs on this Mac and can finish sooner. Captions stay in History if you cancel.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Saved sessions") {
                TextField("Search sessions", text: $query, prompt: Text("Search name, language, or caption text"))
                    .labelsHidden()
                    .accessibilityLabel("Search sessions")
                results
            }
        }
        .formStyle(.grouped)
        .task(id: LoadKey(query: query, refresh: refresh, pruned: model.historyRevision)) { await reload() }
        .alert("Delete old sessions?", isPresented: Binding(
            get: { pendingRetention != nil }, set: { if !$0 { pendingRetention = nil } }),
            presenting: pendingRetention
        ) { period in
            Button("Delete Old Sessions", role: .destructive) { applyRetention(period) }
            Button("Cancel", role: .cancel) {}
        } message: { period in
            Text("Sessions older than \(period.rawValue) days will be deleted. This cannot be undone.")
        }
        .onChange(of: model.snapshot.phase.isActive) { _, active in
            if !active { refresh += 1 }
        }
        .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               onDismiss: { refresh += 1 }) {
            if let selected {
                HistoryDetailView(directory: model.historyDirectory.path, summary: selected)
            }
        }
    }

    @ViewBuilder private var results: some View {
        switch load {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading sessions…").foregroundStyle(.secondary)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(DootStyle.warning).textSelection(.enabled)
            Button("Try Again") { refresh += 1 }
        case .loaded(let sessions) where sessions.isEmpty:
            VStack(alignment: .leading, spacing: 4) {
                Text(query.isEmpty ? "No saved sessions yet." : "No sessions match your search.")
                Text(query.isEmpty
                     ? "Captions from your next capture appear here while \"Save new caption sessions\" is on."
                     : "Try a different name, language code, or word.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .loaded(let sessions):
            ForEach(sessions, id: \.id) { session in
                Button { selected = session } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.displayName).font(.headline)
                            if !session.preview.isEmpty {
                                Text(session.preview).lineLimit(2).foregroundStyle(.secondary)
                            }
                            Text("\(session.languagePair) · \(session.segmentCount) captions")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the captions")
            }
        }
    }

    /// Asks first when the new period deletes saved sessions. Cancel keeps the old period.
    private var retention: Binding<HistoryRetention> {
        Binding(get: { model.preferences.historyRetention }, set: { period in
            if period.needsConfirmation(replacing: model.preferences.historyRetention) {
                pendingRetention = period
            } else {
                applyRetention(period)
            }
        })
    }

    private func applyRetention(_ period: HistoryRetention) {
        model.updatePreferences { $0.historyRetention = period }
        model.pruneHistory()
    }

    /// Loads the list for the current search. A newer search cancels this one.
    private func reload() async {
        if !query.isEmpty {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        if !load.isLoaded { load = .loading }
        let directory = model.historyDirectory.path
        let text = query
        do {
            let sessions = try await HistoryIO.run { try historyList(dir: directory, query: text) }
            guard !Task.isCancelled else { return }
            load = .loaded(sessions)
        } catch {
            guard !Task.isCancelled else { return }
            load = .failed(HistoryIO.message(for: error))
        }
    }
}

/// Shows one saved session with its captions and the actions on it.
@MainActor
private struct HistoryDetailView: View {
    let directory: String
    let summary: HistorySummary
    @Environment(\.dismiss) private var dismiss
    @State private var detail = Detail.loading
    @State private var action = Action.idle
    @State private var title = ""
    @State private var confirmingDelete = false

    private enum Detail {
        case loading, loaded(HistorySession), failed(String)
    }

    private enum Action {
        case idle, working, done(String), failed(String)
    }

    private static let formats: [ExportFormat] = [.txt, .srt, .vtt, .json]

    private var working: Bool {
        if case .working = action { return true }
        return false
    }

    private var session: HistorySession? {
        if case .loaded(let session) = detail { return session }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text((session?.summary ?? summary).displayName).font(.title2.bold())
                    Text(summary.languagePair).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                TextField("Session name", text: $title, prompt: Text("Leave empty to show the start time"))
                    .onSubmit(rename)
                    .onChange(of: title) { _, value in
                        // History accepts a name of at most 120 characters.
                        if value.unicodeScalars.count > 120 {
                            title = String(String.UnicodeScalarView(value.unicodeScalars.prefix(120)))
                        }
                    }
                Button("Save Name", action: rename)
            }
            .disabled(session == nil || working)
            actionStatus
            captions
            HStack {
                Button("Copy All Text", action: copy)
                Menu("Export") {
                    ForEach(Self.formats, id: \.self) { format in
                        Button(HistoryExport.fileExtension(format).uppercased()) { export(format) }
                    }
                }
                .fixedSize()
                Spacer()
                Button("Delete…", role: .destructive) { confirmingDelete = true }
            }
            .disabled(session == nil || working)
        }
        .padding(24)
        .frame(width: 600, height: 520)
        .confirmationDialog("Delete this session permanently?", isPresented: $confirmingDelete) {
            Button("Delete Session", role: .destructive, action: delete)
        } message: {
            Text("The saved captions cannot be recovered.")
        }
        .task { await open() }
    }

    @ViewBuilder private var actionStatus: some View {
        switch action {
        case .idle: EmptyView()
        case .working:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Working…").foregroundStyle(.secondary)
            }
        case .done(let message):
            Label(message, systemImage: "checkmark.circle").foregroundStyle(DootStyle.accent)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(DootStyle.warning).textSelection(.enabled)
        }
    }

    @ViewBuilder private var captions: some View {
        switch detail {
        case .loading:
            ProgressView("Loading captions…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(DootStyle.warning).textSelection(.enabled)
                Button("Try Again") { Task { await open() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let session) where session.segments.isEmpty:
            Text("This session has no captions.").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let session):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(session.segments.enumerated()), id: \.offset) { _, segment in
                        let identity = SpeakerIdentity(speaker: segment.speaker, overlapping: segment.overlapping)
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(Self.clock(segment.startMs))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                HistorySpeakerBadge(identity: identity)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(segment.text.isEmpty ? segment.source : segment.text)
                                    if !segment.text.isEmpty, !segment.source.isEmpty {
                                        Text(segment.source).font(.callout).foregroundStyle(.secondary)
                                    }
                                }
                                .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.trailing, 8)
            }
        }
    }

    /// Formats the time from the session start as m:ss, or h:mm:ss after an hour.
    private static func clock(_ milliseconds: UInt64) -> String {
        let seconds = Int(milliseconds / 1_000)
        let (hours, minutes, rest) = (seconds / 3_600, seconds % 3_600 / 60, seconds % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    private func open() async {
        detail = .loading
        let (directory, id) = (directory, summary.id)
        do {
            let loaded = try await HistoryIO.run { try historyLoad(dir: directory, id: id) }
            title = loaded.summary.title
            detail = .loaded(loaded)
        } catch {
            detail = .failed(HistoryIO.message(for: error))
        }
    }

    /// Runs blocking History work, then hands the result to `finish` on the main actor.
    private func perform<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T, finish: @escaping @MainActor (T) -> Void
    ) {
        action = .working
        Task {
            do {
                let value = try await HistoryIO.run(work)
                action = .idle
                finish(value)
            } catch {
                action = .failed(HistoryIO.message(for: error))
            }
        }
    }

    private func rename() {
        let (directory, id, name) = (directory, summary.id, title)
        perform({
            try historyRename(dir: directory, id: id, title: name)
            return try historyLoad(dir: directory, id: id)
        }, finish: { reloaded in
            detail = .loaded(reloaded)
            action = .done("Name saved.")
        })
    }

    private func copy() {
        guard let session else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(session.segments.map { $0.text.isEmpty ? $0.source : $0.text }
            .joined(separator: "\n"), forType: .string)
        action = .done("Copied \(session.segments.count) captions.")
    }

    private func export(_ format: ExportFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = HistoryExport.fileName(for: summary, format: format)
        panel.allowedContentTypes = [UTType(filenameExtension: HistoryExport.fileExtension(format)) ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let (directory, id) = (directory, summary.id)
        perform({
            let content = try historyExport(dir: directory, id: id, format: format)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }, finish: { action = .done("Saved \(url.lastPathComponent).") })
    }

    private func delete() {
        let (directory, id) = (directory, summary.id)
        perform({ try historyDelete(dir: directory, id: id) }, finish: { dismiss() })
    }
}

/// Use the same speaker numbers and overlap symbol as the live overlay.
private struct HistorySpeakerBadge: View {
    let identity: SpeakerIdentity

    var body: some View {
        if let label = identity.historyLabel {
            HStack(spacing: 5) {
                if identity.isOverlapping {
                    Image(systemName: "person.2.fill").font(.caption2)
                } else {
                    Circle()
                        .fill(CaptionOverlayView.finishedBarColor(for: identity))
                        .overlay { Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75) }
                        .frame(width: 8, height: 8)
                }
                Text(label).font(.caption.weight(.medium))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(identity.accessibilityLabel ?? label)
        }
    }
}
