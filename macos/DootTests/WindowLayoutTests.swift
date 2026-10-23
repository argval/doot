import AppKit
import SwiftUI
import XCTest

@testable import Doot

final class WindowLayoutTests: XCTestCase {
  /// Saves native renderings for visual checks at the supported sizes and appearances.
  @MainActor
  func testWindowSizesAndAppearances() throws {
    for (label, appearance, scheme) in [
      ("light", NSAppearance.Name.aqua, ColorScheme.light),
      ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark),
    ] {
      for size in [NSSize(width: 800, height: 700), NSSize(width: 1_000, height: 1_000)] {
        let host = NSHostingView(
          rootView: DootSettingsView(model: AppModel(preview: true)).background(.background).environment(\.colorScheme, scheme))
        let window = NSWindow(
          contentRect: NSRect(origin: .zero, size: size),
          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFront(nil)
        // SwiftUI renders after attachment to a window, on the next run-loop turn.
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        // NavigationSplitView installs a toolbar on attachment, which changes the content size.
        window.setContentSize(size)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, size)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        window.appearance?.performAsCurrentDrawingAppearance {
          host.cacheDisplay(in: host.bounds, to: bitmap)
        }
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(label)-\(Int(size.width))x\(Int(size.height))"
        attachment.lifetime = .keepAlways
        add(attachment)
        window.close()
      }
    }
  }
}
