import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

/// Bounded mono store between the microphone tap and the capture worker. When the worker falls
/// behind, the oldest frames go first and are counted. One lock guards all state.
final class MicrophoneBuffer: @unchecked Sendable {
  private struct Block {
    var samples: [Float]
    var read = 0
    var nanoseconds: UInt64
  }

  /// About 1 MiB of Float32, the same bound as the system audio ring.
  static let defaultCapacity = 1 << 18

  private let lock = NSLock()
  private let sampleRate: Double
  private let capacity: Int
  private var blocks: [Block] = []
  private var stored = 0
  private var dropped: UInt64 = 0
  private var callbacks: UInt64 = 0

  init(sampleRate: Double, capacity: Int = defaultCapacity) {
    self.sampleRate = sampleRate
    self.capacity = capacity
  }

  var droppedFrames: UInt64 { lock.withLock { dropped } }
  var callbackCount: UInt64 { lock.withLock { callbacks } }

  /// Averages the channels into one mono channel. Channels must have the same length.
  static func downMix(_ channels: [[Float]]) -> [Float] {
    guard let first = channels.first else { return [] }
    guard channels.count > 1 else { return first }
    var mono = [Float](repeating: 0, count: first.count)
    for channel in channels {
      for frame in mono.indices { mono[frame] += channel[frame] }
    }
    let scale = 1 / Float(channels.count)
    for frame in mono.indices { mono[frame] *= scale }
    return mono
  }

  /// Stores one tap block. `nanoseconds` is the host time of its first frame.
  func append(_ samples: [Float], nanoseconds: UInt64) {
    lock.withLock {
      callbacks += 1
      guard !samples.isEmpty else { return }
      blocks.append(Block(samples: samples, nanoseconds: nanoseconds))
      stored += samples.count
      while stored > capacity, var oldest = blocks.first {
        let excess = min(stored - capacity, oldest.samples.count - oldest.read)
        oldest.read += excess
        stored -= excess
        dropped += UInt64(excess)
        if oldest.read == oldest.samples.count { blocks.removeFirst() } else { blocks[0] = oldest }
      }
    }
  }

  /// Copies up to `samples.count` frames of the oldest block, with the host time of the first one.
  func read(into samples: inout [Float]) -> (count: Int, nanoseconds: UInt64)? {
    lock.withLock {
      guard var oldest = blocks.first, !samples.isEmpty else { return nil }
      let count = min(samples.count, oldest.samples.count - oldest.read)
      samples.replaceSubrange(0..<count, with: oldest.samples[oldest.read..<oldest.read + count])
      let nanoseconds = oldest.nanoseconds + UInt64(Double(oldest.read) / sampleRate * 1_000_000_000)
      oldest.read += count
      stored -= count
      if oldest.read == oldest.samples.count { blocks.removeFirst() } else { blocks[0] = oldest }
      return (count, nanoseconds)
    }
  }
}

/// Reads the default input device through an `AVAudioEngine` input tap. The tap block runs off
/// the real-time thread, so it may allocate: it down-mixes each block and stores it in a
/// `MicrophoneBuffer` that the capture worker drains.
final class MicrophoneCapture: CaptureSource {
  private var engine: AVAudioEngine?
  private var buffer: MicrophoneBuffer?
  private var observer: NSObjectProtocol?
  private var inputDevice: AudioObjectID = 0
  /// Set when the engine reports a configuration change. The engine stops itself then.
  private let configurationChanged = OSAllocatedUnfairLock(initialState: false)
  private(set) var sampleRate: UInt32 = 0

  var droppedFrames: UInt64 { buffer?.droppedFrames ?? 0 }
  var callbackCount: UInt64 { buffer?.callbackCount ?? 0 }
  var isRunning: Bool { engine != nil }

  /// Checks access, then starts a new engine on the current default input device.
  func start() throws {
    guard engine == nil else { throw SessionError.failed("The previous capture could not be released.") }
    try Self.requestAccess()
    do {
      inputDevice = try Self.defaultInputDevice()
      let engine = AVAudioEngine()
      self.engine = engine
      let input = engine.inputNode
      let format = input.outputFormat(forBus: 0)
      // An invalid format here would make `installTap` raise an exception, so it is checked first.
      guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved, format.channelCount > 0,
        format.sampleRate.isFinite, format.sampleRate >= 8_000, format.sampleRate <= 384_000,
        format.sampleRate.rounded() == format.sampleRate
      else {
        throw SessionError.failed("Doot cannot read the microphone's audio format. Choose another input in System Settings → Sound.")
      }
      let store = MicrophoneBuffer(sampleRate: format.sampleRate)
      buffer = store
      sampleRate = UInt32(format.sampleRate)
      configurationChanged.withLock { $0 = false }
      // About 100 ms per block keeps each block well inside the loop's 250 ms age limit.
      input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: format) { pcm, time in
        guard let data = pcm.floatChannelData else { return }
        let frames = Int(pcm.frameLength)
        let channels = (0..<Int(pcm.format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: frames)) }
        let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
        let duration = UInt64(Double(frames) / pcm.format.sampleRate * 1_000_000_000)
        let first = time.isHostTimeValid ? AudioConvertHostTimeToNanos(time.hostTime) : now - min(now, duration)
        store.append(MicrophoneBuffer.downMix(channels), nanoseconds: first)
      }
      observer = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
      ) { [configurationChanged] _ in configurationChanged.withLock { $0 = true } }
      engine.prepare()
      do { try engine.start() } catch {
        throw SessionError.failed("The microphone could not start. \(error.localizedDescription)")
      }
    } catch {
      stop()
      throw error
    }
  }

  @discardableResult
  func stop() -> String? {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
    buffer = nil
    return nil
  }

  deinit { stop() }

  func read(into samples: inout [Float]) throws -> (count: Int, nanoseconds: UInt64)? {
    buffer?.read(into: &samples)
  }

  /// A new default input device or an engine configuration change (for example a new sample
  /// rate) restarts capture on the current device.
  func routeChanged() throws -> Bool {
    if configurationChanged.withLock({ $0 }) { return true }
    return try Self.defaultInputDevice() != inputDevice
  }

  private static func defaultInputDevice() throws -> AudioObjectID {
    try SystemAudioCapture.defaultDevice(kAudioHardwarePropertyDefaultInputDevice,
      operation: "Find microphone", missing: "No microphone is available. Connect one and start again.")
  }

  /// Asks for microphone access the first time and blocks this worker until the user answers.
  /// A denial throws `audioAccess`; the app offers the Microphone privacy pane for it.
  private static func requestAccess() throws {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return
    case .notDetermined:
      let answered = DispatchSemaphore(value: 0)
      let granted = OSAllocatedUnfairLock(initialState: false)
      AVCaptureDevice.requestAccess(for: .audio) { allowed in
        granted.withLock { $0 = allowed }
        answered.signal()
      }
      answered.wait()
      if granted.withLock({ $0 }) { return }
    default: break
    }
    throw SessionError.audioAccess(
      "Doot has no microphone access. Allow Doot in System Settings → Privacy & Security → Microphone, then start again.")
  }
}
