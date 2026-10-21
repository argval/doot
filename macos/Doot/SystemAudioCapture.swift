import AudioToolbox
import CoreAudio
import DootCore
import Foundation

/// Owns the tap on the session worker. The IOProc and its buffer stay entirely in C.
final class SystemAudioCapture {
  private var tap: AudioObjectID = 0
  private var device: AudioObjectID = 0
  private var ioProc: AudioDeviceIOProcID?
  private var buffer: OpaquePointer?
  private(set) var sampleRate: UInt32 = 0
  private(set) var outputDevice: AudioObjectID = 0

  var droppedFrames: UInt64 { buffer.map(doot_capture_buffer_dropped_frames) ?? 0 }
  var callbackCount: UInt64 { buffer.map(doot_capture_buffer_callback_count) ?? 0 }

  /// Creates a private, unmuted mono tap of every process except Doot.
  func start() throws {
    precondition(buffer == nil)
    do {
      outputDevice = try Self.defaultOutputDevice()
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
      description.isPrivate = true
      description.muteBehavior = .unmuted
      try Self.check(AudioHardwareCreateProcessTap(description, &tap), "Create system audio tap")
      var format = AudioStreamBasicDescription()
      address = Self.address(kAudioTapPropertyFormat)
      size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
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
        "Create capture device")
      guard let storage = doot_capture_buffer_create() else {
        throw SessionError.failed("Cannot allocate the system audio buffer.")
      }
      buffer = storage
      try Self.check(
        doot_capture_buffer_register(storage, device, &ioProc),
        "Create capture callback")
      try Self.check(AudioDeviceStart(device, ioProc), "Start system audio capture")
    } catch {
      stop()
      throw error
    }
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
  func read(into samples: inout [Float]) throws -> (count: Int, nanoseconds: UInt64)? {
    guard let buffer else { return nil }
    guard !doot_capture_buffer_invalid_format(buffer) else {
      throw SessionError.failed("The capture format changed. Stop and start capture again.")
    }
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
  func routeChanged() throws -> Bool {
    if try Self.defaultOutputDevice() != outputDevice { return true }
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
    var output: AudioObjectID = 0
    var address = address(kAudioHardwarePropertyDefaultOutputDevice)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    try check(
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &output),
      "Find audio output device")
    guard output != kAudioObjectUnknown else {
      throw SessionError.failed("No audio output device is available. Connect one and start again.")
    }
    return output
  }

  private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
  }

  private static func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else {
      throw SessionError.failed(
        "\(operation) failed (Core Audio \(status)). If access was denied, enable Doot in System Settings → Privacy & Security → Screen & System Audio Recording, then restart Doot.")
    }
  }
}

/// Batches capture into 50 ms pushes. All FFI work runs on the session worker.
enum LiveSession {
  static func run(
    settings: EngineSettings, journal: EventJournal,
    onReady: @Sendable () throws -> Void = {},
    progress: @escaping @Sendable (String) -> Void
  ) throws {
    try journal.checkCancellation()
    progress("Requesting system audio access…")
    let capture = SystemAudioCapture()
    var activeEngine: Engine?
    var dropped: UInt64 = 0
    defer {
      let total = dropped + capture.droppedFrames
      let warning = capture.stop()
      activeEngine?.stop()
      if let warning { journal.captureStatus(warning) }
      journal.captureStatus("Capture stopped. Dropped \(total) audio frames.")
    }
    try capture.start()
    try journal.checkCancellation()
    progress("Starting voice detector and connecting…")
    let engine = try Engine(settings: settings, listener: journal)
    activeEngine = engine
    var scratch = [Float](repeating: 0, count: Int(DOOT_CAPTURE_CHUNK_FRAMES))
    let connectionDeadline = Date().addingTimeInterval(15)
    while !journal.isConnected {
      try journal.checkCancellation()
      while try capture.read(into: &scratch) != nil {}
      guard Date() < connectionDeadline else {
        throw SessionError.failed("ASR did not connect within 15 seconds. Check the key and network.")
      }
      Thread.sleep(forTimeInterval: 0.01)
    }
    // Audio recorded before the provider was ready must not add startup latency.
    while try capture.read(into: &scratch) != nil {}
    try onReady()
    progress("Listening to system audio. Play a video or other speech.")
    var pending = [Float]()
    var pendingStart: UInt64 = 0
    var lastRouteCheck = Date()
    var lastCallback = Date()
    var callbacks = capture.callbackCount
    var receivedAudio = false
    var warnedSilent = false
    let started = Date()
    while true {
      try journal.checkCancellation()
      let now = Date()
      if now.timeIntervalSince(lastRouteCheck) >= 0.25 {
        lastRouteCheck = now
        if try capture.routeChanged() {
          dropped += capture.droppedFrames
          if let warning = capture.stop() { throw SessionError.failed(warning) }
          dropped += UInt64(pending.count)
          pending.removeAll(keepingCapacity: true)
          try capture.start()
          callbacks = capture.callbackCount
          lastCallback = now
          journal.captureStatus("Audio output changed. Capture restarted at \(capture.sampleRate) Hz.")
        }
      }
      if capture.callbackCount != callbacks {
        callbacks = capture.callbackCount
        lastCallback = now
      } else if now.timeIntervalSince(lastCallback) > 5 {
        throw SessionError.failed(
          "No system audio callbacks for 5 seconds. Check audio access and the output device, then start again.")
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
          if !receivedAudio && chunk.contains(where: { abs($0) >= 0.01 }) {
            receivedAudio = true
            if warnedSilent { progress("Listening to system audio.") }
          }
          try engine.pushAudio(samples: chunk, sampleRate: capture.sampleRate)
          pending.removeFirst(chunkSize)
          pendingStart += UInt64(Double(chunkSize) / Double(capture.sampleRate) * 1_000_000_000)
        }
      }
      if !receivedAudio && !warnedSilent && now.timeIntervalSince(started) >= 8 {
        warnedSilent = true
        progress("No audible system audio. Play speech. If it is already playing, check Doot's audio permission in System Settings and restart Doot.")
      }
      Thread.sleep(forTimeInterval: 0.005)
    }
  }
}
