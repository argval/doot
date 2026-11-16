import CoreAudio
import XCTest

@testable import Doot

/// Groups fake audio processes under fake apps. No Core Audio or running app is read.
final class AppAudioTests: XCTestCase {
  private let chrome = AppAudio.App(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 100,
    bundlePath: "/Applications/Google Chrome.app")
  private let canary = AppAudio.App(bundleID: "com.google.Chrome.canary", name: "Google Chrome Canary", pid: 150,
    bundlePath: "/Applications/Google Chrome Canary.app")
  private let safari = AppAudio.App(bundleID: "com.apple.Safari", name: "Safari", pid: 200,
    bundlePath: "/Applications/Safari.app")
  private let terminal = AppAudio.App(bundleID: "com.apple.Terminal", name: "Terminal", pid: 400,
    bundlePath: "/System/Applications/Utilities/Terminal.app")
  private let dootPID: pid_t = 999

  private var apps: [AppAudio.App] { [chrome, canary, safari, terminal] }

  private func process(_ object: AudioObjectID, pid: pid_t, _ bundleID: String, path: String = "",
    responsible: pid_t? = nil) -> AppAudio.Process {
    AppAudio.Process(object: object, pid: pid, bundleID: bundleID, path: path, responsiblePID: responsible)
  }

  func testMainAppAndHelperInsideTheBundleAreTappedTogether() {
    let processes = [
      process(10, pid: 100, "com.google.Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
      // Chrome's audio service: launched from Terminal, so macOS holds Terminal responsible.
      process(11, pid: 101, "com.google.Chrome.helper",
        path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
        responsible: 400),
      process(12, pid: 500, "com.spotify.client"),
    ]
    XCTAssertEqual(AppAudio.objects(for: "com.google.Chrome", processes: processes, apps: apps, excluding: dootPID), [10, 11])
  }

  func testHelperBundleIDMatchesTheLongestAppID() {
    let helper = process(20, pid: 151, "com.google.Chrome.canary.helper")
    XCTAssertEqual(AppAudio.owner(of: helper, among: apps)?.name, "Google Chrome Canary")
    XCTAssertEqual(AppAudio.owner(of: process(21, pid: 102, "com.google.Chrome.helper.Renderer"), among: apps)?.name,
      "Google Chrome")
  }

  func testAudioFromAProcessOutsideTheBundleUsesTheResponsibleApp() {
    let webKit = process(30, pid: 201, "com.apple.WebKit.GPU",
      path: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU",
      responsible: 200)
    XCTAssertEqual(AppAudio.objects(for: "com.apple.Safari", processes: [webKit], apps: apps, excluding: dootPID), [30])
    var unknown = webKit
    unknown.responsiblePID = nil
    XCTAssertNil(AppAudio.owner(of: unknown, among: apps),
      "Without the private responsibility lookup, Safari's WebKit audio has no owner.")
  }

  func testNoMatchGivesNoProcesses() {
    let processes = [process(40, pid: 500, "com.spotify.client"), process(41, pid: 600, "", path: "/usr/bin/afplay")]
    XCTAssertTrue(AppAudio.objects(for: "com.google.Chrome", processes: processes, apps: apps, excluding: dootPID).isEmpty)
    XCTAssertTrue(AppAudio.objects(for: "us.zoom.xos", processes: processes, apps: apps, excluding: dootPID).isEmpty,
      "An app that is not running has no processes.")
  }

  func testDootIsNeverTappedOrListed() {
    let doot = AppAudio.App(bundleID: "dev.doot.phase2", name: "Doot", pid: dootPID, bundlePath: "/Applications/Doot.app")
    let processes = [
      process(50, pid: dootPID, "dev.doot.phase2", path: "/Applications/Doot.app/Contents/MacOS/Doot"),
      process(51, pid: 100, "com.google.Chrome"),
    ]
    XCTAssertTrue(AppAudio.objects(for: "dev.doot.phase2", processes: processes, apps: apps + [doot], excluding: dootPID).isEmpty)
    XCTAssertEqual(AppAudio.playingApps(processes: processes, apps: apps + [doot], excluding: dootPID).map(\.name),
      ["Google Chrome"])
  }

  func testPlayingAppsListEachOwnerOnce() {
    let processes = [
      process(60, pid: 100, "com.google.Chrome"),
      process(61, pid: 101, "com.google.Chrome.helper"),
      process(62, pid: 201, "com.apple.WebKit.GPU", responsible: 200),
      process(63, pid: 700, "com.apple.audio.coreaudiod"),
    ]
    XCTAssertEqual(AppAudio.playingApps(processes: processes, apps: apps, excluding: dootPID).map(\.name),
      ["Google Chrome", "Safari"])
  }
}
