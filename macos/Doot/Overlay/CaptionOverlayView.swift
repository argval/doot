import AppKit
import QuartzCore
import SwiftUI

enum DootStyle {
    static let accent = Color(red: 216 / 255, green: 228 / 255, blue: 142 / 255)
    static let ink = Color(red: 245 / 255, green: 245 / 255, blue: 239 / 255)
    static let olive = Color(red: 89 / 255, green: 101 / 255, blue: 46 / 255)
    static let oliveHighlight = Color(red: 138 / 255, green: 156 / 255, blue: 76 / 255)
    static let charcoal = Color(red: 25 / 255, green: 26 / 255, blue: 23 / 255)
    static let warning = Color(red: 1, green: 0.67, blue: 0.63)
    static let speakerSky = Color(red: 130 / 255, green: 196 / 255, blue: 235 / 255)
    static let speakerAmber = Color(red: 238 / 255, green: 186 / 255, blue: 120 / 255)
    static let speakerLavender = Color(red: 194 / 255, green: 168 / 255, blue: 232 / 255)
    static let speakerRose = Color(red: 238 / 255, green: 152 / 255, blue: 156 / 255)
    static let speakerMint = Color(red: 126 / 255, green: 214 / 255, blue: 190 / 255)
}

/// Non-color visual cue paired with a finished caption's speaker bar.
enum SpeakerVisualCue: Equatable, Sendable {
    case speaker(label: String)
    case overlapping(symbol: String)
}

struct CaptionOverlayView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @State private var pointerInside = false
    @State private var sourceLanguageOpen = false
    @State private var targetLanguageOpen = false
    @State private var dropTargeted = false

    private var popupOpen: Bool {
        Self.popupMenuOpen || sourceLanguageOpen || targetLanguageOpen
    }
    private var revealed: Bool {
        OverlayAppearance.revealed(hovered: pointerInside, focused: focused,
                                   voiceOver: NSWorkspace.shared.isVoiceOverEnabled,
                                   popupOpen: popupOpen)
    }
    private var showsChrome: Bool {
        OverlayAppearance.showsHoverChrome(
            hovered: pointerInside,
            voiceOver: NSWorkspace.shared.isVoiceOverEnabled,
            popupOpen: popupOpen)
    }
    private var fill: Double {
        OverlayAppearance.fill(idleOpacity: model.preferences.idleOpacity, revealed: revealed,
                               reduceTransparency: reduceTransparency, increaseContrast: contrast == .increased)
    }

    /// Covers the caption plate while a file or link is dragged over it (ported from doot-legacy).
    private var dropHint: some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(OverlayMetrics.cornerRadius), style: .continuous)
        return shape.fill(DootStyle.charcoal)
            .overlay { shape.strokeBorder(DootStyle.accent, lineWidth: 2) }
            .overlay {
                Label("Drop audio, video, or a link to make captions", systemImage: "arrow.down.doc")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(DootStyle.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 16)
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: OverlayMetrics.hoverChromeGap) {
            HStack {
                Spacer(minLength: 8)
                if showsChrome {
                    languageChip
                        .padding(.trailing, OverlayMetrics.chromePadding)
                        .transition(.opacity)
                }
            }
            .frame(height: OverlayMetrics.hoverChromeHeight, alignment: .bottom)

            // Caption glyphs must not steal hits — they sit above OverlayDragRegion /
            // the hosting view, which is what actually moves the panel.
            captionColumn
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(OverlayDragRegion())
                .background(OverlayGlass(fill: fill))
                .clipShape(RoundedRectangle(cornerRadius: CGFloat(OverlayMetrics.cornerRadius), style: .continuous))
                .overlay { if dropTargeted { dropHint } }
                .overlay(alignment: .bottomTrailing) {
                    OverlayResizeHandle()
                        .frame(width: OverlayMetrics.resizeHandle, height: OverlayMetrics.resizeHandle)
                        .padding(.trailing, OverlayMetrics.chromePadding)
                        .padding(.bottom, OverlayMetrics.chromePadding)
                        .opacity(showsChrome ? 1 : 0)
                        .allowsHitTesting(showsChrome)
                        .accessibilityLabel("Resize captions")
                }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsChrome)
        .onHover { pointerInside = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            model.importDroppedFiles(urls)
        } isTargeted: { dropTargeted = $0 }
        .onChange(of: model.languagesLocked) { _, locked in
            if locked {
                sourceLanguageOpen = false
                targetLanguageOpen = false
            }
        }
        .onChange(of: sourceLanguageOpen) { _, open in
            if open {
                targetLanguageOpen = false
                makeOverlayKey()
            }
        }
        .onChange(of: targetLanguageOpen) { _, open in
            if open {
                sourceLanguageOpen = false
                makeOverlayKey()
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .preferredColorScheme(.dark)
    }

    private static var popupMenuOpen: Bool {
        NSApp.windows.contains { $0.isVisible && $0.level == .popUpMenu }
    }

    private func makeOverlayKey() {
        NSApp.windows.first { $0.identifier == DootWindow.overlay }?.makeKey()
    }

    private var captionColumn: some View {
        GeometryReader { geometry in
            // The Cancel button needs 44 pt plus an 8 pt gap. Move it beside the text in a short panel.
            let compact = model.snapshot.fileImport != nil && model.snapshot.banner == nil
                && !model.snapshot.lines.isEmpty && geometry.size.height < captionLineHeight + 52
            let layout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            layout {
                ZStack(alignment: .leading) {
                    if model.snapshot.lines.isEmpty {
                        primaryIdleLine
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .transition(.opacity)
                    } else {
                        captionStack
                            .allowsHitTesting(false)
                            .transaction { $0.animation = nil }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.snapshot.lines.isEmpty)
                if compact, let progress = model.snapshot.fileImport {
                    let percent = "\(Int(progress.fraction * 100))%"
                    statusRow(model.snapshot.phase.isPaused ? "Paused\n" + percent : percent)
                        .frame(width: 192)
                        .help(status ?? progress.text)
                } else if !model.snapshot.lines.isEmpty {
                    captionStatus(lineLimit: geometry.size.height >= captionLineHeight + 40 ? 2 : 1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var captionStack: some View {
        let lines = model.snapshot.lines
        let spacing = isLooseScript ? 5.0 : 2.0
        let textInset = Self.textInset(for: lines, labelsEnabled: model.speakerModel == .ready && model.preferences.speakerColours)
        return GeometryReader { geo in
            let textWidth = max(1, Double(geo.size.width) - textInset)
            let sources = lines.map {
                showsOriginal($0) ? OverlayCaptionLayout.textHeight(
                    text: $0.sourceText, width: textWidth, fontSize: model.preferences.fontSize * 0.7, lineSpacing: 0) : 0
            }
            let heights = lines.indices.map {
                OverlayCaptionLayout.textHeight(
                    text: lines[$0].text, width: textWidth,
                    fontSize: model.preferences.fontSize, lineSpacing: spacing)
                    + (sources[$0] > 0 ? 2 + sources[$0] : 0)
            }
            let placements = OverlayCaptionLayout.placements(
                heights: heights,
                viewport: Double(geo.size.height),
                spacing: Self.captionSpacing,
                lineHeight: captionLineHeight)
            let presentedIDs = Self.presentedSegmentIDs(lines: lines, placements: placements)
            let rows = placements.map { PlacementRow(id: lines[$0.index].rowID, placement: $0) }
            VStack(alignment: .leading, spacing: Self.captionSpacing) {
                ForEach(rows) { item in
                    let index = item.placement.index
                    clippedCaption(
                        lines[index],
                        isLatest: index == lines.count - 1,
                        clip: item.placement.clip,
                        measuredHeight: heights[index],
                        sourceHeight: sources[index],
                        textInset: textInset)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
            .clipped()
            .background {
                OverlayPresentationProbe(segments: presentedIDs) { [id = model.sessionID] segments in
                    guard id == model.sessionID else { return }
                    model.recordOverlayPresented(segments: segments)
                }
                .id(model.sessionID)
                .allowsHitTesting(false)
            }
        }
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
    }

    /// Pairs a layout placement with its row's unique identity so split segments never duplicate view IDs.
    private struct PlacementRow: Identifiable {
        let id: CaptionLine.RowID
        let placement: OverlayCaptionPlacement
    }

    private static let captionSpacing = 8.0
    /// Accent bar plus the gap before the text when no speaker badge is shown.
    static let captionTextInset = 13.0
    /// Bar, compact speaker badge (`S1`–`S8` or overlap icon), and gap before the text.
    static let speakerCueInset = 42.0
    private static let speakerBadgeWidth: CGFloat = 26
    private static let speakerBadgeHeight: CGFloat = 18

    /// Reserve the gutter before a late label arrives so it cannot reflow the live caption.
    static func textInset(for lines: [CaptionLine], labelsEnabled: Bool = false) -> Double {
        labelsEnabled || lines.contains { speakerVisualCue(for: $0) != nil } ? speakerCueInset : captionTextInset
    }

    /// Collects visible parent segment IDs in display order without duplicates when a segment splits.
    static func presentedSegmentIDs(
        lines: [CaptionLine], placements: [OverlayCaptionPlacement]
    ) -> [UInt64] {
        var seen: Set<UInt64> = []
        return placements.compactMap { placement in
            let line = lines[placement.index]
            guard !line.faded, !line.text.isEmpty, seen.insert(line.id).inserted else { return nil }
            return line.id
        }
    }

    private var captionLineHeight: Double {
        let font = NSFont.systemFont(ofSize: model.preferences.fontSize, weight: .medium)
        let extra = isLooseScript ? 5.0 : 2.0
        return Double(font.ascender - font.descender + font.leading) + extra
    }

    private func showsOriginal(_ line: CaptionLine) -> Bool {
        model.preferences.showOriginalText && model.preferences.translateEnabled
            && !line.sourceText.isEmpty && line.sourceText != line.text
    }

    /// `sourceHeight` is the wrapped height of the source line, or 0 when it is not shown.
    private func clippedCaption(
        _ line: CaptionLine,
        isLatest: Bool,
        clip: OverlayCaptionClip,
        measuredHeight: Double,
        sourceHeight: Double,
        textInset: Double
    ) -> some View {
        let height: Double
        let alignment: Alignment
        var tail: OverlayCaptionTail?
        switch clip {
        case .full:
            height = measuredHeight
            alignment = isLatest ? .bottomLeading : .topLeading
        case .latestTail(let maxHeight):
            // The newest words of both lines stay in view, so the source line does not
            // vanish once a caption grows taller than the bar.
            let split = OverlayCaptionLayout.tailSplit(
                maxHeight: maxHeight, lineHeight: captionLineHeight,
                sourceHeight: sourceHeight,
                sourceLineHeight: sourceLineHeight, gap: 2)
            tail = split
            height = split.translation + (split.source > 0 ? 2 + split.source : 0)
            alignment = .bottomLeading
        }
        let showSource = tail.map { $0.source > 0 } ?? showsOriginal(line)
        return Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: max(1, CGFloat(height)))
            .overlay(alignment: alignment) {
                captionBody(line, showSource: showSource, textInset: textInset, tail: tail)
            }
            .clipped()
    }

    private var sourceLineHeight: Double {
        let font = NSFont.systemFont(ofSize: model.preferences.fontSize * 0.7)
        return Double(font.ascender - font.descender + font.leading)
    }

    /// Shows only the newest lines of `content` that fit in `height`; `nil` shows all of it.
    @ViewBuilder
    private func newestLines<Content: View>(_ content: Content, height: Double?) -> some View {
        if let height {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: max(1, CGFloat(height)))
                .overlay(alignment: .bottomLeading) { content }
                .clipped()
        } else {
            content
        }
    }

    /// `tail` limits each part to its newest lines; `nil` shows both parts whole.
    private func captionBody(
        _ line: CaptionLine,
        showSource: Bool,
        textInset: Double,
        tail: OverlayCaptionTail? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            newestLines(captionText(line)
                .font(.system(size: model.preferences.fontSize, weight: .medium))
                .lineSpacing(isLooseScript ? 5 : 2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Self.accessibilityLabel(for: line)),
                height: tail?.translation)
            if showSource {
                newestLines(Text(line.sourceText)
                    .font(.system(size: model.preferences.fontSize * 0.7))
                    .foregroundStyle(DootStyle.ink.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true), height: tail?.source)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(line.faded ? 0 : (model.snapshot.failure != nil && line.hasTranslation && !line.translationFinal ? 0.65 : 1))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: line.faded)
        .accessibilityHidden(line.faded)
        .padding(.leading, textInset)
        .background(alignment: .leading) {
            speakerGutter(for: line)
                .accessibilityHidden(true)
                // Speaker attribution comes up to about 3 s after the line finishes, so it fades in.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: line.speakerIdentity)
        }
    }

    /// Leading vertical bar plus non-color speaker badge aligned with the first visible text line.
    private func speakerGutter(for line: CaptionLine) -> some View {
        let badgeTop = max(0, CGFloat((captionLineHeight - Double(Self.speakerBadgeHeight)) / 2) - 1)
        return HStack(alignment: .top, spacing: 4) {
            speakerBar(for: line)
            if let cue = Self.speakerVisualCue(for: line) {
                speakerBadge(for: cue, identity: line.speakerIdentity)
                    .padding(.top, badgeTop)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func speakerBar(for line: CaptionLine) -> some View {
        if !line.isLive, line.speakerIdentity.isOverlapping {
            HStack(spacing: 1) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(DootStyle.warning)
                    .frame(width: 1.5)
                RoundedRectangle(cornerRadius: 1)
                    .fill(DootStyle.warning)
                    .frame(width: 1.5)
            }
            .frame(width: 4, alignment: .leading)
        } else {
            RoundedRectangle(cornerRadius: 2)
                .fill(barColor(for: line))
                .frame(width: 3)
                .frame(width: 4, alignment: .leading)
        }
    }

    @ViewBuilder
    private func speakerBadge(for cue: SpeakerVisualCue, identity: SpeakerIdentity) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        switch cue {
        case .speaker(let label):
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(DootStyle.ink)
                .frame(width: Self.speakerBadgeWidth, height: Self.speakerBadgeHeight)
                .background(Self.speakerBadgeFill(for: identity), in: shape)
                .overlay { shape.strokeBorder(Self.speakerBadgeBorder(for: identity), lineWidth: 1) }
        case .overlapping(let symbol):
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DootStyle.warning)
                .frame(width: Self.speakerBadgeWidth, height: Self.speakerBadgeHeight)
                .background(DootStyle.warning.opacity(0.18), in: shape)
                .overlay {
                    shape.strokeBorder(
                        DootStyle.warning.opacity(0.85),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                    )
                }
        }
    }

    private var primaryIdleLine: some View {
        ZStack(alignment: .leading) {
            if let failure = model.snapshot.banner {
                failureRow(failure)
            } else if let status {
                statusRow(status)
            } else {
                emptyState
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.snapshot.banner)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: status != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.snapshot.phase)
    }

    private func captionStatus(lineLimit: Int) -> some View {
        ZStack(alignment: .leading) {
            if let failure = model.snapshot.banner {
                failureRow(failure, lineLimit: lineLimit).padding(.top, 8)
            } else if let status {
                statusRow(status, lineLimit: lineLimit).padding(.top, 8)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.snapshot.banner)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: status != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.snapshot.phase)
    }

    private func failureRow(_ failure: CaptionFailure, lineLimit: Int = 2) -> some View {
        OverlayStatusRow(message: failure.message, symbol: "exclamationmark.triangle.fill",
                         warning: true, lineLimit: lineLimit, actions: actions(for: failure))
            .padding(.trailing, OverlayMetrics.resizeHandle)
    }

    /// Buttons that match what the user can do: permission problems open Privacy settings.
    private func actions(for failure: CaptionFailure) -> [OverlayStatusAction] {
        switch failure.recovery {
        case .history:
            return [OverlayStatusAction(title: "History", label: "Open History settings",
                                        run: { model.recover(.history) }, minimumHeight: 44)]
        case .audioPermissions, .microphonePermission:
            var list = [OverlayStatusAction(title: "Privacy Settings", label: "Open Privacy Settings",
                                            run: { model.recover(failure.recovery) })]
            if model.snapshot.failure != nil {
                list.append(OverlayStatusAction(title: "Retry", label: "Start capture again", run: { model.recover(.retry) }))
            }
            return list
        case .retry:
            return [OverlayStatusAction(title: "Retry", label: "Start capture again", run: { model.recover(.retry) }),
                    OverlayStatusAction(title: "Settings", label: "Open Settings", run: { model.recover(nil) })]
        case nil:
            return [OverlayStatusAction(title: "Settings", label: "Open Settings", run: { model.recover(nil) })]
        }
    }

    private func statusRow(_ message: String, lineLimit: Int = 2) -> some View {
        let busy = model.snapshot.phase == .starting || model.snapshot.phase == .stopping
            || model.snapshot.phase == .preparingImport || model.snapshot.phase == .finishingImport
            || model.snapshot.phase == .downloading
        let actions = model.snapshot.fileImport == nil && model.snapshot.download == nil ? [] : [OverlayStatusAction(
            title: "Cancel", label: "Cancel file import", run: model.stop, minimumHeight: 44)]
        return OverlayStatusRow(message: message,
                                symbol: model.clickThrough ? "cursorarrow.slash"
                                    : (model.snapshot.phase.isPaused ? "pause.fill" : "ellipsis"),
                                busy: busy, lineLimit: lineLimit, actions: actions)
            .padding(.trailing, OverlayMetrics.resizeHandle)
    }

    private var languageChip: some View {
        HStack(spacing: 8) {
            Button {
                model.updatePreferences { $0.toggleTranslation() }
            } label: {
                Image(systemName: "translate")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.preferences.translateEnabled ? DootStyle.accent : DootStyle.ink)
            }
            .help(model.preferences.translateEnabled ? "Switch to transcription" : "Translate captions")
            .accessibilityLabel(model.preferences.translateEnabled ? "Translation on" : "Translation off")
            .disabled(model.languagesLocked)
            OverlayLanguagePicker(
                    selection: model.preferences.sourceLanguage,
                    allowingAuto: true,
                    transcribing: !model.preferences.translates,
                    choices: model.languageChoices(source: true),
                    help: "Speech language",
                    disabled: model.languagesLocked,
                    isOpen: $sourceLanguageOpen
                ) { code in
                    model.updatePreferences { $0.sourceLanguage = code }
                }
            if model.preferences.translateEnabled {
                Image(systemName: "arrow.right").font(.system(size: 9))
                OverlayLanguagePicker(
                selection: model.preferences.targetLanguage,
                allowingAuto: false,
                choices: model.languageChoices(source: false),
                help: "Translate to",
                disabled: model.languagesLocked,
                isOpen: $targetLanguageOpen
            ) { code in
                model.updatePreferences { $0.targetLanguage = code }
                }
            }
            Rectangle().fill(DootStyle.ink.opacity(0.28)).frame(width: 1, height: 12)
            Button(action: model.toggleCapture) {
                Image(systemName: model.snapshot.phase.isRunning ? "stop.fill" : "record.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DootStyle.accent)
            }
            .help("\(model.captureLabel) · ⌘⇧D")
            .accessibilityLabel(model.captureLabel)
            .disabled((model.snapshot.phase == .stopping)
                      || model.quitting)
            if let pauseLabel = model.pauseLabel {
                Button(action: model.togglePause) {
                    Image(systemName: model.snapshot.phase.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DootStyle.accent)
                }
                .help(pauseLabel)
                .accessibilityLabel(pauseLabel)
                .disabled(model.quitting)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .buttonStyle(.plain)
        .padding(.horizontal, OverlayMetrics.chipPaddingX)
        .padding(.vertical, OverlayMetrics.chipPaddingY)
        .background(OverlayGlass(fill: fill, capsule: true))
        .clipShape(Capsule())
        .fixedSize()
    }

    private var emptyState: some View {
        HStack(alignment: .center, spacing: 8) {
            if model.snapshot.phase == .capturing {
                Image(systemName: "waveform").foregroundStyle(DootStyle.accent)
            }
            Text(model.snapshot.phase == .capturing ? "Listening…" : "Hover to start · ⌘⇧D")
                .font(.system(size: 16, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(DootStyle.ink)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private var status: String? {
        if let progress = model.snapshot.fileImport {
            let prefix = switch model.snapshot.phase {
            case .preparingImport: "Preparing · "
            case .finishingImport: "Finishing captions · "
            case .importPaused: (model.snapshot.pauseReason ?? "Paused") + " · "
            case .stopping: "Cancelling · "
            default: ""
            }
            return prefix + progress.text
        }
        if model.clickThrough { return "Click-through enabled · Use the menu bar to unlock" }
        switch model.snapshot.phase {
        case .starting: return "Starting captions…"
        case .stopping: return "Stopping…"
        case .downloading: return model.snapshot.download?.text ?? "Downloading…"
        case .demo: return "Sample captions · no audio is captured"
        case .paused: return ["Paused · no audio is sent", model.snapshot.pauseReason].compactMap { $0 }.joined(separator: " ")
        default: return model.snapshot.notice
        }
    }
    private func barColor(for line: CaptionLine) -> Color {
        line.isLive ? DootStyle.accent : Self.finishedBarColor(for: line.speakerIdentity)
    }

    /// Bar colour for a finished line's typed speaker state.
    static func finishedBarColor(for identity: SpeakerIdentity) -> Color {
        switch identity {
        case .unknown: DootStyle.ink.opacity(0.3)
        case .confirmed(let speaker): finishedBarColor(speaker: speaker)
        case .overlapping: DootStyle.warning
        }
    }

    /// Bar colour for a confirmed speaker. Speakers 1 to 8 have distinct colours; others stay neutral.
    static func finishedBarColor(speaker: UInt8?) -> Color {
        switch speaker {
        case 1: DootStyle.accent
        case 2: DootStyle.ink
        case 3: DootStyle.olive
        case 4: DootStyle.speakerSky
        case 5: DootStyle.speakerAmber
        case 6: DootStyle.speakerLavender
        case 7: DootStyle.speakerRose
        case 8: DootStyle.speakerMint
        default: DootStyle.ink.opacity(0.3)
        }
    }

    /// Non-color visual cue shown beside the bar on finished lines with known speaker or overlap.
    static func speakerVisualCue(for line: CaptionLine) -> SpeakerVisualCue? {
        guard !line.isLive else { return nil }
        switch line.speakerIdentity {
        case .unknown: return line.isLaidOut ? .speaker(label: "?") : nil
        case .confirmed(let speaker): return .speaker(label: "S\(speaker)")
        case .overlapping: return .overlapping(symbol: "person.2.fill")
        }
    }

    /// VoiceOver text for a caption row, including confirmed speaker or overlapping-speech prefix.
    static func accessibilityLabel(for line: CaptionLine) -> String {
        if line.isLaidOut, line.speakerIdentity == .unknown { return "Unknown speaker: \(line.text)" }
        guard !line.isLive, let prefix = line.speakerIdentity.accessibilityLabel else {
            return line.text
        }
        return "\(prefix): \(line.text)"
    }

    private static func speakerBadgeFill(for identity: SpeakerIdentity) -> Color {
        switch identity {
        case .confirmed(3): DootStyle.olive.opacity(0.55)
        case .confirmed(let speaker): finishedBarColor(speaker: speaker).opacity(0.2)
        case .overlapping: DootStyle.warning.opacity(0.18)
        case .unknown: .clear
        }
    }

    private static func speakerBadgeBorder(for identity: SpeakerIdentity) -> Color {
        switch identity {
        case .confirmed(3): DootStyle.oliveHighlight
        case .confirmed(let speaker): finishedBarColor(speaker: speaker).opacity(0.85)
        case .overlapping: DootStyle.warning.opacity(0.85)
        case .unknown: .clear
        }
    }

    /// Keeps the committed prefix readable while the tentative tail can still change. Both parts
    /// are one text with one font, so a word that becomes committed only changes colour.
    private func captionText(_ line: CaptionLine) -> Text {
        let (committed, tentative) = line.hasTranslation
            ? (line.committed, line.tentative) : (line.sourceCommitted, line.sourceTentative)
        return Text(committed).foregroundColor(DootStyle.ink)
            + Text(tentative).foregroundColor(DootStyle.ink.opacity(0.65))
    }
    private var displayLanguage: String {
        let language = model.preferences.translateEnabled ? model.preferences.targetLanguage : model.preferences.sourceLanguage
        return language.split(separator: "-").first.map(String.init) ?? language
    }
    private var isRTL: Bool { ["ar", "he", "fa", "ur", "ks", "sd"].contains(displayLanguage) }
    private var isLooseScript: Bool {
        isRTL || ["hi", "bn", "gu", "kn", "ml", "mr", "od", "pa", "ta", "te", "as", "ja", "ko", "zh", "th"].contains(displayLanguage)
    }
}

/// One button beside a status message; `label` is the VoiceOver text.
struct OverlayStatusAction {
    let title: String
    let label: String
    let run: () -> Void
    var minimumHeight: CGFloat = 0
}

/// Status stays in the layout, so it cannot cover the newest caption.
struct OverlayStatusRow: View {
    let message: String
    let symbol: String
    var busy = false
    var warning = false
    var lineLimit = 2
    var actions: [OverlayStatusAction] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(warning ? DootStyle.warning : DootStyle.accent)
                .symbolEffect(.pulse, isActive: busy && !reduceMotion)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            Text(message)
                .foregroundStyle(warning ? DootStyle.warning : DootStyle.ink.opacity(0.75))
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentTransition(.opacity)
                .allowsHitTesting(false)
                .background(OverlayDragRegion(help: message))
            ForEach(actions, id: \.title) { action in
                Button(action.title, action: action.run)
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(DootStyle.ink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .frame(minHeight: action.minimumHeight)
                    .background(DootStyle.ink.opacity(0.1), in: Capsule())
                    .contentShape(Capsule())
                    .accessibilityLabel(action.label)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .fixedSize(horizontal: false, vertical: true)
        .transition(.opacity)
    }
}

struct OverlayListeningIndicator: View {
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<5) { index in
                Capsule()
                    .fill(DootStyle.accent.opacity(0.8))
                    .frame(width: 3, height: 18)
                    .scaleEffect(y: (6 + Double(index % 3 + 1) * 3 + OverlayAppearance.unit(level) * 10) / 26)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: level)
        .accessibilityHidden(true)
    }
}

struct OverlayLanguagePicker: View {
    let selection: String
    let allowingAuto: Bool
    /// Translation is off, so only languages Transcribe Live lists are offered.
    var transcribing = false
    var choices: [CaptionLanguage]?
    let help: String
    let disabled: Bool
    @Binding var isOpen: Bool
    let onSelect: (String) -> Void
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var results: [CaptionLanguage] {
        (choices ?? CaptionLanguage.choices(allowingAuto: allowingAuto, transcribing: transcribing))
            .filter { $0.matches(query) }
    }

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 3) {
                Text(CaptionLanguage(id: selection).label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .opacity(0.7)
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityValue(CaptionLanguage(id: selection).label)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(DootStyle.ink.opacity(0.55))
                    TextField("Search languages", text: $query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onSubmit { choose(results.first) }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                if results.isEmpty {
                    Text("No matching languages")
                        .font(.callout)
                        .foregroundStyle(DootStyle.ink.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.top, 8)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(results) { language in
                                Button {
                                    choose(language)
                                } label: {
                                    HStack {
                                        Text(language.label)
                                        Spacer(minLength: 8)
                                        if language.id == selection {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(DootStyle.accent)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(DootStyle.ink)
            .padding(10)
            .frame(width: 260, height: 320)
            .preferredColorScheme(.dark)
            .onAppear {
                query = ""
                Task { @MainActor in searchFocused = true }
            }
            .onChange(of: isOpen) { _, open in
                if !open { query = "" }
            }
        }
    }

    private func choose(_ language: CaptionLanguage?) {
        guard let language else { return }
        onSelect(language.id)
        isOpen = false
    }
}

/// Liquid Glass plate behind captions. On macOS 26 this is `NSGlassEffectView` in the regular
/// (text-legible) style; older systems use HUD material. Captions stay in the hosting view so
/// hiding the plate at actually-clear cannot hide the text.
struct OverlayGlass: NSViewRepresentable {
    let fill: Double
    var cornerRadius: Double = OverlayMetrics.cornerRadius
    var capsule: Bool = false
    func makeNSView(context: Context) -> GlassView { GlassView() }
    func updateNSView(_ view: GlassView, context: Context) {
        view.update(fill, cornerRadius: cornerRadius, capsule: capsule)
    }

    final class GlassView: NSView {
        private let hud = NSVisualEffectView()
        private let tint = NSView()
        private var liquid: NSView?
        private var capsule = false
        private var cornerRadius = OverlayMetrics.cornerRadius
        override var isOpaque: Bool { false }
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            hud.material = .hudWindow
            hud.blendingMode = .behindWindow
            hud.state = .active
            hud.wantsLayer = true
            hud.layer?.cornerCurve = .continuous
            hud.layer?.masksToBounds = true
            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView()
                glass.style = .regular
                glass.appearance = NSAppearance(named: .darkAqua)
                liquid = glass
                embed(glass)
            } else {
                embed(hud)
            }
            embed(tint)
            tint.wantsLayer = true
            tint.layer?.cornerCurve = .continuous
            tint.layer?.masksToBounds = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            applyRadius(resolvedRadius())
        }
        func update(_ fill: Double, cornerRadius: Double = OverlayMetrics.cornerRadius, capsule: Bool = false) {
            self.capsule = capsule
            self.cornerRadius = cornerRadius
            applyRadius(resolvedRadius())
            let plate = OverlayAppearance.glassAlpha(fill: fill)
            let cover = OverlayAppearance.cover(fill: fill)
            let glassTint = OverlayAppearance.tint(fill: fill)
            let showGlass = OverlayAppearance.showsGlass(fill: fill)
            if #available(macOS 26.0, *), let glass = liquid as? NSGlassEffectView {
                glass.style = .regular
                glass.tintColor = Self.charcoal(alpha: glassTint)
                glass.alphaValue = CGFloat(plate)
                glass.isHidden = !showGlass
                tint.layer?.backgroundColor = Self.charcoal(alpha: cover).cgColor
            } else {
                hud.alphaValue = CGFloat(plate)
                hud.isHidden = !showGlass
                tint.layer?.backgroundColor = Self.charcoal(alpha: max(cover, glassTint)).cgColor
            }
            if window?.identifier == DootWindow.overlay {
                window?.hasShadow = OverlayAppearance.showsShadow(fill: fill)
            }
        }
        private func resolvedRadius() -> CGFloat {
            if capsule {
                return min(max(bounds.width, 0), max(bounds.height, 0)) / 2
            }
            return CGFloat(cornerRadius)
        }
        private func applyRadius(_ radius: CGFloat) {
            if #available(macOS 26.0, *), let glass = liquid as? NSGlassEffectView {
                glass.cornerRadius = radius
            }
            hud.layer?.cornerRadius = radius
            tint.layer?.cornerRadius = radius
        }
        private func embed(_ view: NSView) {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        private static func charcoal(alpha: Double) -> NSColor {
            NSColor(calibratedRed: 25 / 255, green: 26 / 255, blue: 23 / 255, alpha: CGFloat(alpha))
        }
    }
}

/// A display callback after the overlay draws approximates when the text becomes visible.
private struct OverlayPresentationProbe: NSViewRepresentable {
    let segments: [UInt64]
    let onPresent: ([UInt64]) -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.onPresent = onPresent
        if view.segments != segments {
            view.segments = segments
            view.needsDisplay = true
        }
    }

    final class ProbeView: NSView {
        var segments: [UInt64] = []
        var onPresent: (([UInt64]) -> Void)?
        private var link: CADisplayLink?
        private var drawn: [UInt64] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            guard !segments.isEmpty, drawn != segments else { return }
            drawn = segments
            guard link == nil else { return }
            let next = displayLink(target: self, selector: #selector(tick(_:)))
            next.add(to: .main, forMode: .common)
            link = next
        }

        @objc private func tick(_ sender: CADisplayLink) {
            sender.invalidate()
            guard sender === link else { return }
            link = nil
            guard window?.isVisible == true else { return }
            // If the stack changed before refresh, count only captions still on screen.
            onPresent?(drawn.filter(segments.contains))
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            link?.invalidate()
            link = nil
            drawn = []
            super.viewWillMove(toWindow: newWindow)
        }
    }
}
