import AppKit
import DootCore
import SwiftUI
import XCTest

@testable import Doot

final class WindowLayoutTests: XCTestCase {
  /// Uses a fake import worker and an empty History folder. No service or user preferences are used.
  @MainActor
  func testImportProgressAtSmallAndLargeSizes() async throws {
    let name = "doot-layout-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let model = AppModel(defaults: defaults, importRunner: { _, _, _, journal, ready, progress, _ in
      try ready()
      let settings = HostedSettings(srcLang: "en", dstLang: nil, historyDir: nil, speakerLabels: true)
      let hosted = try HostedEngine(settings: settings, listener: journal)
      hosted.finish(source: "Are you ready? Yes.", translation: "", startMs: 0, endMs: 1_500)
      hosted.addSpeaker(speaker: 1, startMs: 0, endMs: 1_100)
      hosted.addSpeaker(speaker: 8, startMs: 1_100, endMs: 1_500)
      hosted.speakersCovered(throughMs: 1_500)
      hosted.finish(source: "Let's go.", translation: "", startMs: 1_600, endMs: 2_000)
      hosted.addSpeaker(speaker: 1, startMs: 1_600, endMs: 2_000)
      hosted.addSpeaker(speaker: 8, startMs: 1_750, endMs: 2_000)
      hosted.stop()
      progress(ImportProgress(name: "Lecture with a long file name.mov", position: 123, duration: 300))
      while true { try journal.checkCancellation(); Thread.sleep(forTimeInterval: 0.005) }
    }, offersImportExport: false,
      historyDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(name))
    model.beginMediaImport(URL(fileURLWithPath: "/lecture.mov"))
    defer { model.stop() }
    let end = Date().addingTimeInterval(3)
    while model.snapshot.fileImport?.position != 123 || model.snapshot.lines.count != 3 {
      guard Date() < end else { return XCTFail("Expected import progress, two separate speakers and one overlapping line.") }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(model.snapshot.lines.map(\.speaker), [1, 8, nil])
    XCTAssertEqual(model.snapshot.lines.map(\.text), ["Are you ready?", "Yes.", "Let's go."])
    XCTAssertEqual(model.snapshot.lines.last?.speakerIdentity, .overlapping)
    model.pause()
    for (label, appearance, scheme) in [
      ("light", NSAppearance.Name.aqua, ColorScheme.light),
      ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark),
    ] {
      for (page, size, view) in [
        ("history", NSSize(width: 760, height: 520), AnyView(DootSettingsView(model: model, page: .history))),
        ("history", NSSize(width: 1_000, height: 1_000), AnyView(DootSettingsView(model: model, page: .history))),
        ("overlay", NSSize(width: 520, height: 126), AnyView(CaptionOverlayView(model: model))),
        ("overlay", NSSize(width: 1_200, height: 406), AnyView(CaptionOverlayView(model: model))),
      ] {
        let host = NSHostingView(rootView: view.background(.background).environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        window.setContentSize(size)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        window.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
        let file = URL(fileURLWithPath: "/tmp/doot-step4-import-\(page)-\(label)-\(Int(size.width)).png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
        window.close()
      }
    }
  }
  /// Captures the new controls without starting capture or downloading language assets.
  @MainActor
  func testAppleControlsAtSmallAndLargeSizes() throws {
    let model = AppModel(preview: true)
    model.updatePreferences { $0.speechRoute = .apple; $0.translateEnabled = true }
    for (name, appearance, scheme) in [
      ("light", NSAppearance.Name.aqua, ColorScheme.light),
      ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark),
    ] {
      for size in [NSSize(width: 760, height: 520), NSSize(width: 1_000, height: 1_000)] {
        let views: [(String, AnyView)] = [
          ("apple-setup", AnyView(SetupView(model: model, advancedExpanded: true))),
          ("apple-usage", AnyView(DootSettingsView(model: model, page: .connection))),
          ("sound-cues", AnyView(DootSettingsView(model: model, page: .captions))),
        ]
        for (page, view) in views {
          let host = NSHostingView(rootView: view.background(.background).environment(\.colorScheme, scheme))
          let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
          window.isReleasedWhenClosed = false
          window.appearance = NSAppearance(named: appearance)
          window.contentView = host
          window.orderFront(nil)
          RunLoop.current.run(until: Date().addingTimeInterval(0.2))
          window.setContentSize(size)
          window.layoutIfNeeded()
          host.layoutSubtreeIfNeeded()
          XCTAssertEqual(host.bounds.size, size)
          let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
          window.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
          let image = NSImage(size: size)
          image.addRepresentation(bitmap)
          let attachment = XCTAttachment(image: image)
          attachment.name = "\(page)-\(name)-\(Int(size.width))"
          attachment.lifetime = .keepAlways
          add(attachment)
          let file = URL(fileURLWithPath: "/tmp/doot-step4-\(page)-\(name)-\(Int(size.width)).png")
          try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
          window.close()
        }
      }
    }
  }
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
