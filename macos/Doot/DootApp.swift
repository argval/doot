import SwiftUI
import AppKit

@main
struct DootApp: App {
    @NSApplicationDelegateAdaptor(DootAppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            DootMenu(model: delegate.model)
        } label: {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 12, height: 12)
                .accessibilityLabel("Doot")
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", action: delegate.model.showSettings).keyboardShortcut(",")
            }
            CommandGroup(replacing: .appInfo) {
                Button("About Doot", action: delegate.model.showSettings)
            }
        }
    }
}

private struct DootMenu: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button(model.captureLabel, action: model.toggleCapture)
            .disabled(model.snapshot.phase == .stopping || model.quitting)
        if let listeningTo = model.snapshot.listeningTo {
            Text(listeningTo)
        }
        if let pauseLabel = model.pauseLabel {
            Button(pauseLabel, action: model.togglePause).disabled(model.quitting)
        }
        Button(model.overlayVisible ? "Hide Overlay" : "Show Overlay", action: model.toggleOverlay)
        Button(model.clickThrough ? "Unlock Overlay" : "Enable Click-through", action: model.toggleClickThrough)
        Divider()
        Button("Settings…", action: model.showSettings).keyboardShortcut(",")
        Divider()
        Button(model.quitting ? "Stopping…" : "Quit Doot") { NSApp.terminate(nil) }.keyboardShortcut("q")
            .disabled(model.quitting)
    }
}

@MainActor
final class DootAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var terminationPending = false

    func applicationDidFinishLaunching(_ notification: Notification) { model.launch() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.showSettings()
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !terminationPending {
            terminationPending = true
            Task {
                await model.shutdown()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
}
