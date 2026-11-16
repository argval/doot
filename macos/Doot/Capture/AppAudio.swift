import AppKit
import CoreAudio
import Darwin

/// Finds the Core Audio processes that play one app's sound. Apps often play through helper
/// processes, so each process is grouped under the user-facing app that owns it (`owner`).
enum AppAudio {
  /// One Core Audio process object. `path` is the executable path; empty when unknown.
  struct Process: Equatable {
    var object: AudioObjectID
    var pid: pid_t
    var bundleID: String
    var path: String
    var responsiblePID: pid_t?
  }

  /// A running app the user can choose. `bundlePath` is the `.app` folder.
  struct App: Equatable {
    var bundleID: String
    var name: String
    var pid: pid_t
    var bundlePath: String
  }

  /// The chosen app has no audio process. Capture fails at once; it does not wait for one.
  struct NotPlaying: LocalizedError {
    let name: String
    var errorDescription: String? { "No audio from \(name) yet. Play something in \(name), then start again." }
  }

  /// The app that owns a process, or nil. Rules, most specific first: the app's own process or
  /// bundle ID, a helper inside the app's bundle, a helper bundle ID ("<app ID>.helper"), then
  /// the process macOS holds responsible (Safari's audio comes from a WebKit process outside Safari).
  static func owner(of process: Process, among apps: [App]) -> App? {
    if let app = apps.first(where: { $0.pid == process.pid || $0.bundleID == process.bundleID }) { return app }
    if !process.path.isEmpty,
      let app = apps.filter({ process.path.hasPrefix($0.bundlePath + "/") }).max(by: { $0.bundlePath.count < $1.bundlePath.count })
    {
      return app
    }
    if let app = apps.filter({ process.bundleID.hasPrefix($0.bundleID + ".") }).max(by: { $0.bundleID.count < $1.bundleID.count }) {
      return app
    }
    guard let responsible = process.responsiblePID, responsible != process.pid else { return nil }
    return apps.first { $0.pid == responsible }
  }

  /// The process objects to tap for the app with `bundleID`, sorted. Doot's own process never matches.
  static func objects(for bundleID: String, processes: [Process], apps: [App], excluding ownPID: pid_t) -> [AudioObjectID] {
    processes.filter { $0.pid != ownPID && owner(of: $0, among: apps)?.bundleID == bundleID }.map(\.object).sorted()
  }

  /// The apps that own at least one audio process, once each. Doot is left out.
  static func playingApps(processes: [Process], apps: [App], excluding ownPID: pid_t) -> [App] {
    var seen = Set<String>()
    return processes.compactMap { $0.pid == ownPID ? nil : owner(of: $0, among: apps) }
      .filter { $0.pid != ownPID && seen.insert($0.bundleID).inserted }
  }

  // MARK: - System reads

  /// The current audio process objects, sorted, so two reads compare cheaply.
  static func processObjects() throws -> [AudioObjectID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = SystemAudioCapture.address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    try SystemAudioCapture.check(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size), "List audio processes")
    var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
    try SystemAudioCapture.check(AudioObjectGetPropertyData(system, &address, 0, nil, &size, &list), "List audio processes")
    return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride)).sorted()
  }

  /// Reads each process's PID, bundle ID, path, and responsible process. A process that exits
  /// during the read is skipped: it plays nothing.
  static func describe(_ objects: [AudioObjectID]) -> [Process] {
    objects.compactMap { object in
      var pid: pid_t = -1
      var address = SystemAudioCapture.address(kAudioProcessPropertyPID)
      var size = UInt32(MemoryLayout<pid_t>.size)
      guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid) == noErr, pid > 0 else { return nil }
      var bundleID: Unmanaged<CFString>?
      address = SystemAudioCapture.address(kAudioProcessPropertyBundleID)
      size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
      let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &bundleID)
      let id = status == noErr ? (bundleID?.takeRetainedValue() as String?) ?? "" : ""
      return Process(object: object, pid: pid, bundleID: id, path: executablePath(pid), responsiblePID: responsiblePID(pid))
    }
  }

  /// Apps that can own audio: regular apps and menu bar apps with a bundle ID.
  static func runningApps() -> [App] {
    NSWorkspace.shared.runningApplications.compactMap { app in
      guard app.activationPolicy != .prohibited, let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
      return App(bundleID: id, name: app.localizedName ?? id, pid: app.processIdentifier, bundlePath: url.path)
    }
  }

  /// The apps that play audio now, as picker choices. Setup calls this when the page appears.
  static func playingSources() throws -> [AudioSource] {
    playingApps(processes: describe(try processObjects()), apps: runningApps(), excluding: getpid())
      .map { .app(bundleID: $0.bundleID, name: $0.name) }
  }

  private static func executablePath(_ pid: pid_t) -> String {
    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return "" }
    return String(cString: path)
  }

  /// macOS's private "responsible process" lookup (`responsibility_get_pid_responsible_for_pid`).
  /// Risk: it is not public API and Apple may remove it. Then this returns nil, and only the bundle
  /// rules in `owner` match, so audio from a process outside the app's bundle (Safari) is missed.
  private static let responsibleLookup: (@convention(c) (pid_t) -> pid_t)? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
      return nil
    }
    return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
  }()

  private static func responsiblePID(_ pid: pid_t) -> pid_t? {
    guard let lookup = responsibleLookup else { return nil }
    let responsible = lookup(pid)
    return responsible > 0 ? responsible : nil
  }
}
