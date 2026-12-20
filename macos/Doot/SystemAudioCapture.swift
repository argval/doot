import AudioToolbox
import CoreAudio
import DootCore
import Foundation

/// Owns the tap on the session worker. The IOProc and its buffer stay entirely in C.
/// With `app` set, the tap holds only that app's audio processes (see `AppAudio`).
final class SystemAudioCapture: CaptureSource {
  private let app: (bundleID: String, name: String)?
  /// The process objects in the tap, and the full process list when the tap was built.
  private var tapped: [AudioObjectID] = []
  private var processList: [AudioObjectID] = []
  private var tap: AudioObjectID = 0
  private var device: AudioObjectID = 0
  private var ioProc: AudioDeviceIOProcID?
  private var buffer: OpaquePointer?
  private(set) var sampleRate: UInt32 = 0
  private(set) var outputDevice: AudioObjectID = 0

  var droppedFrames: UInt64 { buffer.map(doot_capture_buffer_dropped_frames) ?? 0 }
  var callbackCount: UInt64 { buffer.map(doot_capture_buffer_callback_count) ?? 0 }
  var isRunning: Bool { buffer != nil }

  init(app: (bundleID: String, name: String)? = nil) { self.app = app }

  /// Creates a private, unmuted mono tap of every process except Doot, or of the chosen app only.
  /// Throws `AppAudio.NotPlaying` when the chosen app has no audio process.
  func start() throws {
    // A failed stop() keeps HAL objects. Starting over them would leak their IDs.
    guard buffer == nil, tap == 0, device == 0, ioProc == nil else {
      throw SessionError.failed("The previous capture could not be released.")
    }
    do {
      outputDevice = try Self.defaultOutputDevice()
      let description = try app.map(appTap) ?? globalTap()
      description.isPrivate = true
      description.muteBehavior = .unmuted
      try Self.check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap", access: true)
      var format = AudioStreamBasicDescription()
      var address = Self.address(kAudioTapPropertyFormat)
      var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
      try Self.check(
        AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Read tap format")
      try Self.validate(format)
      sampleRate = UInt32(format.mSampleRate)

      let composition: [String: Any] = [
        kAudioAggregateDeviceNameKey: "Doot capture",
        kAudioAggregateDeviceUIDKey: "dev.doot.capture.\(UUID().uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceSubDeviceListKey: [],
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [[
          kAudioSubTapUIDKey: description.uuid.uuidString,
          kAudioSubTapDriftCompensationKey: true,
        ]],
      ]
      try Self.check(
        AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device),
        "Create capture device", access: true)
      guard let storage = doot_capture_buffer_create() else {
        throw SessionError.failed("Cannot allocate the system audio buffer.")
      }
      buffer = storage
      try Self.check(
        doot_capture_buffer_register(storage, device, &ioProc),
        "Create capture callback", access: true)
      try Self.check(AudioDeviceStart(device, ioProc), "Start system audio capture", access: true)
    } catch {
      stop()
      throw error
    }
  }

  /// Every process except Doot's own.
  private func globalTap() throws -> CATapDescription {
    var pid = getpid()
    var process: AudioObjectID = 0
    var address = Self.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    try Self.check(
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process),
      "Find Doot's audio process")
    guard process != kAudioObjectUnknown else {
      throw SessionError.failed("Cannot find Doot's audio process to exclude its own audio.")
    }
    let description = CATapDescription(monoGlobalTapButExcludeProcesses: [process])
    description.name = "Doot system audio"
    return description
  }

  /// A mixdown of the app's current audio processes. Doot's own process is never in it.
  private func appTap(_ app: (bundleID: String, name: String)) throws -> CATapDescription {
    processList = try AppAudio.processObjects()
    tapped = AppAudio.objects(for: app.bundleID, processes: AppAudio.describe(processList),
      apps: AppAudio.runningApps(), excluding: getpid())
    guard !tapped.isEmpty else { throw AppAudio.NotPlaying(name: app.name) }
    let description = CATapDescription(monoMixdownOfProcesses: tapped)
    description.name = "Doot \(app.name) audio"
    return description
  }

  /// Stops callbacks before releasing the callback's storage, then destroys the HAL objects.
  @discardableResult
  func stop() -> String? {
    var failures: [String] = []
    var callbackRemoved = ioProc == nil
    if let ioProc {
      let stopped = AudioDeviceStop(device, ioProc)
      let removed = AudioDeviceDestroyIOProcID(device, ioProc)
      if stopped != noErr { failures.append("Stop callback: \(stopped)") }
      if removed == noErr {
        self.ioProc = nil
        callbackRemoved = true
      } else { failures.append("Remove callback: \(removed)") }
    }
    if device != 0 {
      let removed = AudioHardwareDestroyAggregateDevice(device)
      if removed == noErr {
        device = 0
        ioProc = nil
        callbackRemoved = true
      } else { failures.append("Remove capture device: \(removed)") }
    }
    if tap != 0, device == 0 {
      let removed = AudioHardwareDestroyProcessTap(tap)
      if removed == noErr { tap = 0 }
      else { failures.append("Remove tap: \(removed)") }
    }
    // If HAL cannot detach the callback, retain its storage to prevent a use-after-free.
    if callbackRemoved, let buffer {
      doot_capture_buffer_destroy(buffer)
      self.buffer = nil
    }
    return failures.isEmpty ? nil : "Core Audio cleanup failed. \(failures.joined(separator: "; ")). Restart Doot."
  }

  deinit { stop() }

  /// Copies one captured block on the worker and retains the hardware timestamp for delay checks.
  /// An invalid-format callback enqueues nothing; `routeChanged()` reports it and the loop restarts.
  func read(into samples: inout [Float]) throws -> (count: Int, nanoseconds: UInt64)? {
    guard let buffer else { return nil }
    var hostTime: UInt64 = 0
    var offset: UInt32 = 0
    let count = samples.withUnsafeMutableBufferPointer {
      doot_capture_buffer_read(buffer, $0.baseAddress, UInt32($0.count), &hostTime, &offset)
    }
    guard count > 0 else { return nil }
    guard hostTime != 0 else {
      throw SessionError.failed("Core Audio did not provide a capture timestamp. Restart capture.")
    }
    let nanos = AudioConvertHostTimeToNanos(hostTime)
      + UInt64(Double(offset) / Double(sampleRate) * 1_000_000_000)
    return (Int(count), nanos)
  }

  /// Checks the tap's current format so device changes never feed audio at an obsolete rate.
  /// A callback with an unsupported format counts as a change, because a restart renegotiates it.
  /// In app mode a changed set of the app's processes is a change too. Only a changed process
  /// list (one Core Audio read) leads to the slower per-process reads.
  func routeChanged() throws -> Bool {
    if try Self.defaultOutputDevice() != outputDevice { return true }
    if let buffer, doot_capture_buffer_invalid_format(buffer) { return true }
    if let app {
      let list = try AppAudio.processObjects()
      if list != processList {
        processList = list
        let matched = AppAudio.objects(for: app.bundleID, processes: AppAudio.describe(list),
          apps: AppAudio.runningApps(), excluding: getpid())
        if matched != tapped { return true }
      }
    }
    var format = AudioStreamBasicDescription()
    var address = Self.address(kAudioTapPropertyFormat)
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try Self.check(
      AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Read current tap format")
    try Self.validate(format)
    return format.mSampleRate != Double(sampleRate)
  }

  static func validate(_ format: AudioStreamBasicDescription) throws {
    guard format.mFormatID == kAudioFormatLinearPCM,
      format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
      format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
      format.mBitsPerChannel == 32, format.mChannelsPerFrame == 1,
      format.mBytesPerFrame == 4, format.mFramesPerPacket == 1,
      format.mSampleRate.isFinite, format.mSampleRate >= 8_000,
      format.mSampleRate <= 384_000, format.mSampleRate.rounded() == format.mSampleRate
    else {
      throw SessionError.failed("System audio capture needs mono Float32 PCM at 8,000–384,000 Hz.")
    }
  }

  private static func defaultOutputDevice() throws -> AudioObjectID {
    try defaultDevice(kAudioHardwarePropertyDefaultOutputDevice, operation: "Find audio output device",
      missing: "No audio output device is available. Connect one and start again.")
  }

  /// Reads the default output or input device. `missing` is the error text when there is none.
  static func defaultDevice(_ selector: AudioObjectPropertySelector, operation: String, missing: String) throws -> AudioObjectID {
    var device: AudioObjectID = 0
    var address = address(selector)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    try check(
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device),
      operation)
    guard device != kAudioObjectUnknown else { throw SessionError.failed(missing) }
    return device
  }

  static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
  }

  /// `access` marks calls that fail when macOS denies System Audio Recording access. The text
  /// stays hedged because Core Audio does not name the cause.
  static func check(_ status: OSStatus, _ operation: String, access: Bool = false) throws {
    guard status == noErr else {
      let text = "\(operation) failed (Core Audio \(status))."
      guard access else { throw SessionError.failed(text) }
      throw SessionError.audioAccess(
        "\(text) macOS may have denied Doot's System Audio Recording access. Allow Doot in System Settings → Privacy & Security → Screen & System Audio Recording, then try again.")
    }
  }
}

/// The shared loop can use a fake tap in tests. No test needs audio permission.
protocol CaptureSource: AnyObject {
  var sampleRate: UInt32 { get }
  var droppedFrames: UInt64 { get }
  var callbackCount: UInt64 { get }
  var isRunning: Bool { get }
  func start() throws
  @discardableResult func stop() -> String?
  func read(into samples: inout [Float]) throws -> (count: Int, nanoseconds: UInt64)?
  func routeChanged() throws -> Bool
}

/// Batches capture into 50 ms pushes. All FFI work runs on the session worker. The loop restarts
/// the tap after output changes or callback stalls (see `CaptureSupervisor`) and keeps the
/// engine connected meanwhile.
enum LiveSession {
  /// Seconds without a non-zero sample before the silence warning appears.
  static let silenceWarningDelay: TimeInterval = 8

  static func run(
    settings: EngineSettings, journal: EventJournal,
    onReady: @Sendable () throws -> Void = {},
    soundCues: Bool = false, speakerModel: URL? = nil, source: AudioSource = .systemAudio,
    progress: @escaping @Sendable (String) -> Void
  ) throws {
    try run(journal: journal, capture: source.makeCapture(), source: source, onReady: onReady, makeCue: soundCues ? CaptureDelivery.soundDetector : nil,
      makeSpeakers: CaptureDelivery.speakerDetector(model: speakerModel), progress: progress) { _ in
      progress("Connecting to \(settings.serviceName)…")
      return try GeminiConsumer(settings: settings, journal: journal)
    }
  }

  static func run(
    hosted settings: HostedSettings, journal: EventJournal,
    onReady: @Sendable () throws -> Void, soundCues: Bool, speakerModel: URL? = nil,
    source: AudioSource = .systemAudio,
    progress: @escaping @Sendable (String) -> Void
  ) throws {
    guard #available(macOS 26, *) else { throw SessionError.settings("Apple captions need macOS 26 or later.") }
    let makeConsumer = try AppleRoute.prepare(settings, journal: journal, progress: progress)
    try run(journal: journal, capture: source.makeCapture(), source: source, onReady: onReady,
      makeCue: soundCues ? CaptureDelivery.soundDetector : nil,
      makeSpeakers: CaptureDelivery.speakerDetector(model: speakerModel),
      progress: progress, makeConsumer: makeConsumer)
  }

  /// Both routes share capture, stale-audio drops, restart supervision, and silence warnings.
  /// `source` only words the progress and warning text; `capture` reads the audio.
  static func run(
    journal: EventJournal, capture: any CaptureSource = SystemAudioCapture(), source: AudioSource = .systemAudio,
    onReady: @Sendable () throws -> Void = {}, makeCue: CaptureDelivery.CueFactory? = nil,
    makeSpeakers: CaptureDelivery.SpeakerFactory? = nil,
    progress: @escaping @Sendable (String) -> Void,
    makeConsumer: (UInt32) throws -> any CaptureConsumer
  ) throws {
    try journal.checkCancellation()
    progress(source.requestingText)
    var activeConsumer: CaptureDelivery?
    var dropped: UInt64 = 0
    defer {
      let total = dropped + capture.droppedFrames
      let warning = capture.stop()
      activeConsumer?.stop()
      journal.detach()
      if let warning { journal.captureStatus(warning) }
      journal.captureStatus("Capture stopped. Dropped \(total) audio frames.")
    }
    try capture.start()
    try journal.checkCancellation()
    let consumer = CaptureDelivery(consumer: try makeConsumer(capture.sampleRate), journal: journal, makeCue: makeCue,
      makeSpeakers: makeSpeakers)
    activeConsumer = consumer
    journal.attach(EngineControl(
      setPaused: { consumer.setPaused($0) }, sentSeconds: { consumer.sentSeconds() },
      sendDelaysMs: { consumer.sendDelaysMs() }))
    var scratch = [Float](repeating: 0, count: Int(DOOT_CAPTURE_CHUNK_FRAMES))
    let connectionDeadline = Date().addingTimeInterval(15)
    while try !consumer.ready() {
      try journal.checkCancellation()
      while try capture.read(into: &scratch) != nil {}
      guard Date() < connectionDeadline else {
        throw SessionError.failed("The caption service did not connect within 15 seconds. Check the network.")
      }
      Thread.sleep(forTimeInterval: 0.01)
    }
    // Audio recorded before the provider was ready must not add startup latency.
    while try capture.read(into: &scratch) != nil {}
    try onReady()
    progress(source.startText)
    var pending = [Float]()
    var pendingStart: UInt64 = 0
    var lastRouteCheck = Date()
    var supervisor = CaptureSupervisor(now: Date(), callbacks: capture.callbackCount)
    var activity = AudioActivity()
    var warnedNoSignal = false
    var warnedQuiet = false
    // Time that counts toward the silence warning. Paused time does not count.
    var listened: TimeInterval = 0
    var lastTick = Date()
    while true {
      try journal.checkCancellation()
      let now = Date()
      if !journal.isPaused { listened += now.timeIntervalSince(lastTick) }
      lastTick = now
      var changed = false
      if capture.isRunning, now.timeIntervalSince(lastRouteCheck) >= 0.25 {
        lastRouteCheck = now
        // An unreadable route (device just removed) is treated as a change; restart will say why.
        changed = (try? capture.routeChanged()) ?? true
      }
      switch supervisor.tick(now: now, callbacks: capture.callbackCount, routeChanged: changed) {
      case .none: break
      case .fail(let message): throw SessionError.failed(message)
      case .restart(let reason):
        switch reason {
        case .routeChanged: journal.captureStatus(source.routeChangedText)
        case .stalled: journal.captureStatus(source.stalledText)
        case .retry: break
        }
        dropped += capture.droppedFrames
        if let warning = capture.stop() { throw SessionError.failed(warning) }
        dropped += UInt64(pending.count)
        pending.removeAll(keepingCapacity: true)
        do {
          try capture.start()
          supervisor.restarted(now: Date(), callbacks: capture.callbackCount)
          journal.captureStatus("Capture restarted at \(capture.sampleRate) Hz.")
          progress(source.listeningText)
        } catch let error as AppAudio.NotPlaying {
          // The app's audio processes are gone. Waiting for them is not supported.
          throw error
        } catch {
          if case .fail(let message) = supervisor.restartFailed(
            now: Date(), error: error.localizedDescription)
          {
            throw SessionError.failed(message)
          }
          progress(source.waitingText)
        }
      }
      while let block = try capture.read(into: &scratch) {
        // Old data is discarded on this worker as well as on ring overflow.
        let clock = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
        if clock > block.nanoseconds && clock - block.nanoseconds > 250_000_000 {
          dropped += UInt64(block.count + pending.count)
          pending.removeAll(keepingCapacity: true)
          continue
        }
        let expected = pendingStart + UInt64(Double(pending.count) / Double(capture.sampleRate) * 1_000_000_000)
        if !pending.isEmpty && abs(Double(block.nanoseconds) - Double(expected)) > 20_000_000 {
          dropped += UInt64(pending.count)
          pending.removeAll(keepingCapacity: true)
        }
        if pending.isEmpty { pendingStart = block.nanoseconds }
        pending.append(contentsOf: scratch.prefix(block.count))
        let chunkSize = Int(capture.sampleRate) / 20
        while pending.count >= chunkSize {
          let chunk = Array(pending.prefix(chunkSize))
          journal.recordCapturedAudio(chunk, nanoseconds: pendingStart, sampleRate: capture.sampleRate)
          let hadAudible = activity.receivedAudible
          if activity.observe(chunk[...]) && warnedNoSignal {
            journal.reportNoSignal(false)
            progress(source.listeningText)
          }
          if !hadAudible && activity.receivedAudible && warnedQuiet { progress(source.listeningText) }
          let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
          try consumer.pushCaptured(chunk, sampleRate: capture.sampleRate, ageNs: now > pendingStart ? now - pendingStart : 0)
          pending.removeFirst(chunkSize)
          pendingStart += UInt64(Double(chunkSize) / Double(capture.sampleRate) * 1_000_000_000)
        }
      }
      if !journal.isPaused && !activity.receivedAudible && listened >= silenceWarningDelay {
        if !activity.receivedSignal, !warnedNoSignal {
          // Exact zeros: nothing is playing, or macOS is withholding the audio.
          warnedNoSignal = true
          journal.reportNoSignal(true)
          progress(source.silenceText)
        } else if activity.receivedSignal, !warnedQuiet {
          // Non-zero samples prove access works; the audio is just too quiet to caption.
          warnedQuiet = true
          progress(source.quietText)
        }
      }
      Thread.sleep(forTimeInterval: 0.005)
    }
  }
}

/// Capture and the progress text for each audio source, so messages name what Doot listens to.
extension AudioSource {
  func makeCapture() -> any CaptureSource {
    switch self {
    case .systemAudio: return SystemAudioCapture()
    case .app(let bundleID, let name): return SystemAudioCapture(app: (bundleID, name))
    case .microphone: return MicrophoneCapture()
    }
  }

  var requestingText: String { self == .microphone ? "Requesting microphone access…" : "Requesting system audio access…" }
  var listeningText: String { "Listening to \(heard)." }

  var startText: String {
    switch self {
    case .systemAudio: return "Listening to system audio. Play a video or other speech."
    case .app(_, let name): return "Listening to \(name). Play a video or other speech in \(name)."
    case .microphone: return "Listening to the microphone. Speak near this Mac."
    }
  }

  var routeChangedText: String {
    switch self {
    case .systemAudio: return "Audio output changed. Restarting capture…"
    case .app(_, let name): return "\(name) audio changed. Restarting capture…"
    case .microphone: return "Audio input changed. Restarting capture…"
    }
  }

  var stalledText: String {
    switch self {
    case .systemAudio: return "System audio stopped arriving. Restarting capture…"
    case .app(_, let name): return "Audio from \(name) stopped arriving. Restarting capture…"
    case .microphone: return "Microphone audio stopped arriving. Restarting capture…"
    }
  }

  var waitingText: String {
    self == .microphone
      ? "Waiting for a microphone. Captions resume when one is available."
      : "Waiting for an audio output device. Captions resume when one is available."
  }

  var silenceText: String {
    switch self {
    case .systemAudio:
      return "Only silence has arrived. Nothing may be playing, or macOS may be withholding audio. If speech is playing, check Doot under Privacy & Security → Screen & System Audio Recording."
    case .app(_, let name):
      return "Only silence has arrived from \(name). It may not be playing, or macOS may be withholding audio. If speech is playing, check Doot under Privacy & Security → Screen & System Audio Recording."
    case .microphone:
      return "Only silence has arrived from the microphone. It may be muted. Check the input in System Settings → Sound, and Doot under Privacy & Security → Microphone."
    }
  }

  var quietText: String {
    self == .microphone
      ? "The microphone is very quiet. Speak closer to this Mac."
      : "Audio is arriving but it is very quiet. Play speech to see captions."
  }
}
