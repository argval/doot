import AppKit
import SwiftUI

enum DootWindow {
    static let overlay = NSUserInterfaceItemIdentifier("dev.doot.rust.overlay")
    static let settings = NSUserInterfaceItemIdentifier("dev.doot.rust.settings")
}

@MainActor
final class OverlayPanelController {
    private let panel: CaptionPanel

    init(model: AppModel) {
        panel = CaptionPanel(
            contentRect: NSRect(x: 0, y: 0,
                                width: CGFloat(OverlayMetrics.defaultWidth),
                                height: CGFloat(OverlayMetrics.panelDefaultHeight)),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered, defer: false)
        panel.title = "Doot live captions"
        panel.identifier = DootWindow.overlay
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: CGFloat(OverlayMetrics.minWidth), height: CGFloat(OverlayMetrics.panelMinHeight))
        panel.maxSize = NSSize(width: CGFloat(OverlayMetrics.maxWidth), height: CGFloat(OverlayMetrics.panelMaxHeight))
        let fill = OverlayAppearance.fill(
            idleOpacity: model.preferences.idleOpacity, revealed: false,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        panel.hasShadow = OverlayAppearance.showsShadow(fill: fill)
        let host = CaptionHostingView(rootView: CaptionOverlayView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrameAutosaveName("DootRustOverlay")
        if !panel.setFrameUsingName("DootRustOverlay") { resetPosition() }
        let size = panel.frame.size
        if size.height >= OverlayMetrics.minHeight && size.height < OverlayMetrics.panelMinHeight {
            let grown = size.height + OverlayMetrics.panelChrome
            panel.setFrame(NSRect(x: panel.frame.minX, y: panel.frame.maxY - grown,
                                  width: size.width, height: grown), display: true)
        }
        let fitted = panel.frame.size
        if !OverlayMetrics.isSavedSizeValid(width: Double(fitted.width), height: Double(fitted.height)) { resetPosition() }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) { resetPosition() }
    }

    func show() { panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }
    func setClickThrough(_ enabled: Bool) { panel.ignoresMouseEvents = enabled }
    func resetPosition() {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(
            NSRect(x: screen.midX - CGFloat(OverlayMetrics.defaultWidth) / 2,
                   y: screen.minY + CGFloat(OverlayMetrics.bottomInset),
                   width: CGFloat(OverlayMetrics.defaultWidth),
                   height: CGFloat(OverlayMetrics.panelDefaultHeight)),
            display: true)
    }
    func announce(_ text: String) {
        guard let content = panel.contentView else { return }
        NSAccessibility.post(element: content, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

private final class CaptionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class CaptionHostingView: NSHostingView<CaptionOverlayView> {
    override var isOpaque: Bool { false }
    /// Empty chrome / gaps above the glass plate still need to drag the panel.
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }


}

struct OverlayDragRegion: NSViewRepresentable {
    var help: String? = nil
    func makeNSView(context: Context) -> NSView { DragRegion() }
    func updateNSView(_ nsView: NSView, context: Context) { nsView.toolTip = help }

    private final class DragRegion: NSView {
        override var isOpaque: Bool { false }
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

struct OverlayResizeHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ResizeHandle() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ResizeHandle: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() {
            if #available(macOS 15.0, *) {
                addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
            } else {
                addCursorRect(bounds, cursor: .crosshair)
            }
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 0.9, alpha: 0.6).setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1.5
            // Grip marks sit in the bottom-right; the rest of the view is hit padding.
            for offset in [0.0, 5.0, 10.0] {
                path.move(to: NSPoint(x: bounds.maxX - 4, y: 3 + offset))
                path.line(to: NSPoint(x: bounds.maxX - 18 + offset, y: 16))
            }
            path.stroke()
        }
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            let initial = window.frame
            let start = NSEvent.mouseLocation
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                if next.type == .leftMouseUp { break }
                let mouse = NSEvent.mouseLocation
                let width = min(CGFloat(OverlayMetrics.maxWidth),
                                max(CGFloat(OverlayMetrics.minWidth), initial.width + mouse.x - start.x))
                let height = min(CGFloat(OverlayMetrics.panelMaxHeight),
                                max(CGFloat(OverlayMetrics.panelMinHeight), initial.height - mouse.y + start.y))
                window.setFrame(NSRect(x: initial.minX, y: initial.maxY - height, width: width, height: height), display: true)
            }
        }
    }
}
