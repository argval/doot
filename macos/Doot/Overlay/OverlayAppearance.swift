import AppKit
import Foundation

/// Caption-bar geometry. Sizes are points; the panel, resize grip, and tests share them.
enum OverlayMetrics {
    static let defaultWidth = 720.0
    static let defaultHeight = 110.0
    static let minWidth = 520.0
    static let minHeight = 80.0
    static let maxWidth = 1200.0
    static let maxHeight = 360.0
    static let cornerRadius = 24.0
    static let bottomInset = 48.0
    static let chromePadding = 10.0
    /// Drawn grip plus padding — keep large enough to grab without hunting.
    static let resizeHandle = 32.0
    static let hoverChromeHeight = 40.0
    static let hoverChromeGap = 6.0
    static let chipPaddingX = 18.0
    static let chipPaddingY = 8.0
    static var panelChrome: Double { hoverChromeHeight + hoverChromeGap }
    static var panelDefaultHeight: Double { defaultHeight + panelChrome }
    static var panelMinHeight: Double { minHeight + panelChrome }
    static var panelMaxHeight: Double { maxHeight + panelChrome }

    static func isSavedSizeValid(width: Double, height: Double) -> Bool {
        width >= minWidth && width <= maxWidth && height >= minHeight && height <= panelMaxHeight
    }
}

/// How much of a caption the overlay keeps when the bar is shorter than the stack.
enum OverlayCaptionClip: Equatable, Sendable {
    /// The whole caption fits in the bar.
    case full
    /// Newest words of the latest caption. `maxHeight` is the visible tail.
    case latestTail(maxHeight: Double)
    /// Opening lines of an older caption, so the bar does not start mid-sentence.
    case leading(maxLines: Int)
}

/// Visible heights of the translation and source parts of an overflowing caption. 0 source = hidden.
struct OverlayCaptionTail: Equatable, Sendable {
    let translation: Double
    let source: Double
}

struct OverlayCaptionPlacement: Equatable, Sendable {
    let index: Int
    let clip: OverlayCaptionClip
}

/// Bottom-aligned caption stack for the overlay.
/// The latest line keeps the words just spoken. The caption above it stays
/// visible from its first line, including while the first lines of a session arrive.
enum OverlayCaptionLayout {
    static func placements(
        heights: [Double],
        viewport: Double,
        spacing: Double,
        lineHeight: Double
    ) -> [OverlayCaptionPlacement] {
        guard viewport.isFinite, viewport > 0 else { return [] }
        let spacing = spacing.isFinite ? max(0, spacing) : 0
        let lineHeight = lineHeight.isFinite ? max(0, lineHeight) : 0
        let heights = heights.map { $0.isFinite ? max(0, $0) : 0 }
        guard let latestHeight = heights.last else { return [] }
        if heights.count == 1 || lineHeight <= 0 {
            return [OverlayCaptionPlacement(index: heights.count - 1, clip: tail(latestHeight, viewport))]
        }

        let previousHeight = heights[heights.count - 2]
        let reserved = min(previousHeight, lineHeight)
        let latestRoom = min(latestHeight, max(0, viewport - spacing - reserved))
        // A bar shorter than two lines keeps the latest caption intact.
        if latestRoom + 0.001 < min(latestHeight, lineHeight) {
            return [OverlayCaptionPlacement(index: heights.count - 1, clip: tail(latestHeight, viewport))]
        }
        // Whole lines only, so the live caption is not cut through the middle of a row.
        let latestShown = latestHeight <= latestRoom + 0.001
            ? latestHeight
            : Double(max(1, Int(floor(latestRoom / lineHeight + 0.001)))) * lineHeight

        var remaining = viewport - latestShown
        var older: [OverlayCaptionPlacement] = []
        var index = heights.count - 2
        var allowPartial = true
        while index >= 0 {
            let available = remaining - spacing
            let height = heights[index]
            if height <= available {
                older.append(OverlayCaptionPlacement(index: index, clip: .full))
                remaining = available - height
                allowPartial = false
                index -= 1
                continue
            }
            if allowPartial, available >= lineHeight {
                let lines = max(1, Int(floor(available / lineHeight + 0.001)))
                older.append(OverlayCaptionPlacement(index: index, clip: .leading(maxLines: lines)))
            }
            break
        }
        return older.reversed() + [OverlayCaptionPlacement(
            index: heights.count - 1,
            clip: tail(latestHeight, latestShown)
        )]
    }

    /// Wrapped height of one caption row's text. Matches the overlay font so the
    /// stack can be clipped without waiting for a later layout pass.
    static func textHeight(text: String, width: Double, fontSize: Double, lineSpacing: Double) -> Double {
        let fontSize = fontSize.isFinite ? max(1, fontSize) : 17
        let spacing = lineSpacing.isFinite ? max(0, lineSpacing) : 0
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let singleLine = Double(font.ascender - font.descender + font.leading) + spacing
        guard width.isFinite, width > 1, !text.isEmpty else { return singleLine }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = CGFloat(spacing)
        let bounds = NSAttributedString(string: text, attributes: [
            .font: font,
            .paragraphStyle: style,
        ]).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let measured = ceil(Double(bounds.height))
        return measured.isFinite && measured > 0 ? measured : singleLine
    }

    /// Splits the visible tail of an overflowing latest caption between its translation and
    /// its source line. The source keeps its last one or two lines; the translation gets whole
    /// lines, so no row is cut through. A bar too short for both drops the source.
    static func tailSplit(
        maxHeight: Double, lineHeight: Double,
        sourceHeight: Double, sourceLineHeight: Double, gap: Double
    ) -> OverlayCaptionTail {
        let room = maxHeight.isFinite ? max(0, maxHeight) : 0
        let whole = { (space: Double) -> Double in
            guard lineHeight > 0, space >= lineHeight else { return max(0, space) }
            return floor(space / lineHeight + 0.001) * lineHeight
        }
        guard sourceHeight > 0, sourceLineHeight > 0, lineHeight > 0 else {
            return OverlayCaptionTail(translation: whole(room), source: 0)
        }
        for sourceLines in [2.0, 1.0] {
            let source = min(sourceHeight, sourceLines * sourceLineHeight)
            let translation = whole(room - gap - source)
            if translation + 0.001 >= lineHeight { return OverlayCaptionTail(translation: translation, source: source) }
        }
        return OverlayCaptionTail(translation: whole(room), source: 0)
    }

    private static func tail(_ height: Double, _ room: Double) -> OverlayCaptionClip {
        height <= room + 0.001 ? .full : .latestTail(maxHeight: max(0, room))
    }
}

/// Liquid Glass (or HUD) fill for the captions bar.
/// `fill` is 1 at opaque and 0 at actually clear.
/// Opaque uses a solid charcoal cover because Liquid Glass never goes fully solid.
/// Clear fades the plate to zero before 100% so the last tick is not a pop.
enum OverlayAppearance {
    static let hoverBoost = 0.12

    static func revealed(hovered: Bool, focused: Bool, voiceOver: Bool, popupOpen: Bool = false) -> Bool {
        hovered || focused || voiceOver || popupOpen
    }

    /// Language chip and resize grip. Pointer hover only; focus must not leave them stuck on.
    static func showsHoverChrome(hovered: Bool, voiceOver: Bool, popupOpen: Bool) -> Bool {
        hovered || voiceOver || popupOpen
    }

    static func fill(idleOpacity: Double, revealed: Bool, reduceTransparency: Bool, increaseContrast: Bool) -> Double {
        if reduceTransparency || increaseContrast { return 1 }
        let idle = idleOpacity.isFinite ? min(1, max(0, idleOpacity)) : 0.42
        // Hover tints an already visible panel; it never lifts a clear one out of clear.
        return idle == 0 ? 0 : min(1, idle + (revealed ? hoverBoost : 0))
    }

    static func unit(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let span = edge1 - edge0
        guard span != 0 else { return x >= edge1 ? 1 : 0 }
        let t = unit((x - edge0) / span)
        return t * t * (3 - 2 * t)
    }

    /// Solid charcoal. 1 at 0% transparency so glass cannot show through.
    static func cover(fill: Double) -> Double {
        smoothstep(0.42, 1, unit(fill))
    }

    /// Frosted plate. Eases to 0 with fill so 99% is already nearly clear.
    static func glassAlpha(fill: Double) -> Double {
        smoothstep(0, 0.28, unit(fill))
    }

    /// Charcoal tint on the glass itself, not stacked on top of the solid cover.
    static func tint(fill: Double) -> Double {
        let value = unit(fill)
        return value * (1 - cover(fill: value))
    }

    static func showsGlass(fill: Double) -> Bool {
        glassAlpha(fill: fill) > 0
    }

    static func showsShadow(fill: Double) -> Bool {
        max(cover(fill: fill), glassAlpha(fill: fill)) > 0.04
    }

    static func transparencyPercent(idleOpacity: Double) -> Int {
        let idle = idleOpacity.isFinite ? min(1, max(0, idleOpacity)) : 0.42
        return Int(((1 - idle) * 100).rounded())
    }

    /// Give 35–65% transparency more slider travel without changing the saved opacity.
    static func transparencySliderPosition(idleOpacity: Double) -> Double {
        let transparency = 1 - (idleOpacity.isFinite ? unit(idleOpacity) : 0.42)
        if transparency < 0.35 { return transparency * (0.3 / 0.35) }
        if transparency < 0.65 { return 0.3 + (transparency - 0.35) * (0.4 / 0.3) }
        return 0.7 + (transparency - 0.65) * (0.3 / 0.35)
    }

    static func idleOpacity(sliderPosition: Double) -> Double {
        let position = unit(sliderPosition)
        if position < 0.3 { return 1 - position * (0.35 / 0.3) }
        if position < 0.7 { return 1 - (0.35 + (position - 0.3) * (0.3 / 0.4)) }
        return 1 - (0.65 + (position - 0.7) * (0.35 / 0.3))
    }
}
