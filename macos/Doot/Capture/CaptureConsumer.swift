import DootCore
import Foundation
import os

/// How `CaptureDelivery` should forward a live audio chunk to the speaker detector.
enum SpeakerAudioDelivery: Equatable, Sendable {
  /// Forward without an absolute timeline position (cloud relative timing).
  case relative
  /// Forward anchored at this absolute position in ms (Apple speech timeline).
  case timed(positionMs: UInt64)
  /// Skip forwarding because the consumer dropped this chunk (for example during a restart).
  case skip
}

/// The shared capture loop owns one consumer. All audio work stays off the main actor.
protocol CaptureConsumer: AnyObject, Sendable {
  func ready() throws -> Bool
  func push(_ samples: [Float], sampleRate: UInt32) throws
  func pushCaptured(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws
  func pushCapturedForSpeakers(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws -> SpeakerAudioDelivery
  func sendDelaysMs() -> [UInt64]
  func setPaused(_ paused: Bool)
  func sentSeconds() -> Double
  func addCue(_ text: String)
  /// A span where one speaker talked, or how far the speaker model has reported. See `SpeakerReport`.
  func addSpeaker(_ report: SpeakerReport)
  /// Releases captions waiting for speaker labels after speaker detection stops or fails.
  func speakerDetectionStopped()
  func stop()
}

extension CaptureConsumer {
  func pushCaptured(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws {
    try push(samples, sampleRate: sampleRate)
  }
  func pushCapturedForSpeakers(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws -> SpeakerAudioDelivery {
    try pushCaptured(samples, sampleRate: sampleRate, ageNs: ageNs)
    return .relative
  }
  func sendDelaysMs() -> [UInt64] { [] }
  func addSpeaker(_ report: SpeakerReport) {}
  func speakerDetectionStopped() {}
}

/// Adapts the network engine without changing its connection or pause behavior.
final class GeminiConsumer: CaptureConsumer, Sendable {
  private let engine: any EngineProtocol
  private let journal: EventJournal

  init(settings: EngineSettings, journal: EventJournal) throws {
    self.journal = journal
    engine = try Engine(settings: settings, listener: journal)
  }

  init(engine: any EngineProtocol, journal: EventJournal) {
    self.engine = engine
    self.journal = journal
  }

  func ready() throws -> Bool { journal.isConnected }
  func push(_ samples: [Float], sampleRate: UInt32) throws { try engine.pushAudio(samples: samples, sampleRate: sampleRate) }
  func pushCaptured(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws {
    try engine.pushCapturedAudio(samples: samples, sampleRate: sampleRate, ageNs: ageNs)
  }
  func sendDelaysMs() -> [UInt64] { engine.sendDelaysMs() }
  func setPaused(_ paused: Bool) { engine.setPaused(paused: paused) }
  func sentSeconds() -> Double { engine.sentAudioSeconds() }
  func addCue(_ text: String) { engine.addCue(text: text) }
  func addSpeaker(_ report: SpeakerReport) {
    switch report {
    case .turn(let speaker, let start, let end): engine.addSpeaker(speaker: speaker, startAgoMs: start, endAgoMs: end)
    case .covered(let ago): engine.speakersCovered(coveredAgoMs: ago)
    case .timedTurn, .timedCovered: break
    }
  }
  func stop() { engine.stop() }
}

/// Tests replace the classifier without using SoundAnalysis.
protocol CueInput: Sendable {
  func push(_ samples: [Float])
  func finish() async
  func cancel()
}

extension SoundCueDetector: CueInput {}

/// Gates audio, cues, and speaker turns together. Moves: running ⇄ paused; either → finishing → stopped.
/// A generation rejects classifier callbacks from before a pause or rate change. The speaker
/// model lives for the whole session, so a pause or a new rate keeps the speaker numbers.
final class CaptureDelivery: CaptureConsumer, @unchecked Sendable {
  typealias CueFactory = @Sendable (UInt32, @escaping @Sendable (String) -> Void,
    @escaping @Sendable (any Error) -> Void) throws -> any CueInput
  typealias SpeakerFactory = @Sendable (@escaping SpeakerDetector.OnReport,
    @escaping @Sendable (any Error) -> Void) -> any SpeakerInput
  private enum State { case running, paused, finishing, stopped }
  private enum CueHealth { case enabled, failed }
  private let lock = NSRecursiveLock()
  private var state = State.running
  private var health = CueHealth.enabled
  private var generation: UInt64 = 0
  private var detector: (input: any CueInput, rate: UInt32, generation: UInt64)?
  private let speakers: SpeakerDelivery?
  private let consumer: any CaptureConsumer
  private let journal: EventJournal
  private let makeCue: CueFactory?

  init(consumer: any CaptureConsumer, journal: EventJournal, makeCue: CueFactory? = nil,
       makeSpeakers: SpeakerFactory? = nil) {
    self.consumer = consumer
    self.journal = journal
    self.makeCue = makeCue
    speakers = makeSpeakers.map { SpeakerDelivery(consumer: consumer, journal: journal, make: $0) }
  }

  static let soundDetector: CueFactory = { rate, cue, error in
    try SoundCueDetector(sampleRate: Double(rate), onCue: cue, onError: error)
  }

  /// Nil when speaker colours are off or the speaker model is not downloaded.
  static func speakerDetector(model directory: URL?, capacity: Int = 128) -> SpeakerFactory? {
    guard let directory else { return nil }
    return { report, error in SpeakerDetector(directory: directory, capacity: capacity, onReport: report, onError: error) }
  }

  func ready() throws -> Bool { try consumer.ready() }

  func push(_ samples: [Float], sampleRate: UInt32) throws { _ = try deliver(samples, sampleRate: sampleRate) }
  func pushCaptured(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws {
    _ = try deliver(samples, sampleRate: sampleRate, ageNs: ageNs)
  }
  func sendDelaysMs() -> [UInt64] { consumer.sendDelaysMs() }

  /// Only the worker creates and cancels detectors, and never under the lock: a classifier
  /// callback holds its own lock while it waits for this one. False = not running, nothing sent.
  private func deliver(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64 = 0) throws -> Bool {
    let version: UInt64? = lock.withLock {
      guard state == .running, health == .enabled, makeCue != nil else { return nil }
      if detector?.rate == sampleRate, detector?.generation == generation { return nil }
      generation &+= 1
      return generation
    }
    if let version, let makeCue {
      let old = lock.withLock { let old = detector; detector = nil; return old }
      old?.input.cancel()
      do {
        let input = try makeCue(sampleRate, { [weak self] text in self?.cue(text, generation: version) },
          { [weak self] error in self?.cueFailed(error, generation: version) })
        let kept = lock.withLock {
          guard state == .running, health == .enabled, generation == version else { return false }
          detector = (input, sampleRate, version)
          return true
        }
        if !kept { input.cancel() }
      } catch { cueFailed(error, generation: version) }
    }
    let dispatched: (cue: (any CueInput)?, mode: SpeakerAudioDelivery)? = try lock.withLock {
      guard state == .running else { return nil }
      let mode = try consumer.pushCapturedForSpeakers(samples, sampleRate: sampleRate, ageNs: ageNs)
      return (health == .enabled ? detector?.input : nil, mode)
    }
    guard let dispatched else { return false }
    dispatched.cue?.push(samples)
    speakers?.push(samples, sampleRate: sampleRate, mode: dispatched.mode)
    return true
  }

  func setPaused(_ paused: Bool) {
    lock.withLock {
      guard state == .running || state == .paused else { return }
      state = paused ? .paused : .running
      generation &+= 1
      consumer.setPaused(paused)
    }
  }

  /// A paused file keeps this chunk for retry: false means the chunk was not sent.
  func pushFile(_ samples: [Float], sampleRate: UInt32) throws -> Bool {
    try deliver(samples, sampleRate: sampleRate)
  }

  func sentSeconds() -> Double { consumer.sentSeconds() }

  func addCue(_ text: String) { cue(text, generation: lock.withLock { generation }) }

  private func cue(_ text: String, generation version: UInt64) {
    lock.withLock {
      guard state == .running || state == .finishing,
        health == .enabled, generation == version, !journal.isCancelled else { return }
      journal.expectCue(text)
      consumer.addCue(text)
    }
  }

  private func cueFailed(_ error: any Error, generation version: UInt64) {
    let report = lock.withLock {
      guard health == .enabled, state != .stopped, generation == version else { return false }
      health = .failed
      return true
    }
    if report { journal.captureStatus("Sound cues stopped. Captions continue. \(error.localizedDescription)") }
  }

  /// Drains the classifier and the speaker model before closing the engine. Cleanup cannot
  /// hold capture open forever.
  func stop() {
    let work: (input: (any CueInput)?, generation: UInt64)? = lock.withLock {
      guard state == .running || state == .paused else { return nil }
      state = .finishing
      let input = detector?.input
      detector = nil
      return (input, generation)
    }
    guard let work else { return }
    if let input = work.input {
      do {
        if try LiveSession.blockingWait(1, { await input.finish() }) == nil {
          input.cancel()
          journal.captureStatus("Sound cues did not finish in time. Captions are saved.")
        }
      } catch { journal.captureStatus("Sound cue cleanup failed. \(error.localizedDescription)") }
    }
    // A live Stop cancels the journal before draining the last speaker reports.
    speakers?.finish(drain: true, timeout: 1)
    lock.withLock { state = .stopped; generation = work.generation &+ 1 }
    consumer.stop()
  }
}

/// Reports can arrive after pause or during stop. Close the gate before stopping the engine.
/// Transitions: starting → active → finishing → stopped; starting/active/finishing → failed.
final class SpeakerDelivery: @unchecked Sendable {
  private enum State {
    case starting
    case active(any SpeakerInput)
    case finishing(any SpeakerInput)
    case failed
    case stopped
  }

  private let lock = NSRecursiveLock()
  private var state = State.starting
  private let consumer: any CaptureConsumer
  private let journal: EventJournal

  init(consumer: any CaptureConsumer, journal: EventJournal, make: CaptureDelivery.SpeakerFactory) {
    self.consumer = consumer
    self.journal = journal
    let input = make(
      { [weak self] report in self?.report(report) },
      { [weak self] error in self?.fail(error) })
    let cancelFailed = lock.withLock { () -> Bool in
      guard case .starting = state else { return true }
      state = .active(input)
      return false
    }
    if cancelFailed { input.cancel() }
  }

  private var active: (any SpeakerInput)? {
    lock.withLock {
      if case .active(let input) = state { return input }
      return nil
    }
  }

  func push(_ samples: [Float], sampleRate: UInt32, mode: SpeakerAudioDelivery) {
    switch mode {
    case .relative: active?.push(samples, sampleRate: sampleRate)
    case .timed(let position): active?.push(samples, sampleRate: sampleRate, positionMs: position)
    case .skip: break
    }
  }

  func feed(_ samples: [Float], sampleRate: UInt32, positionMs: UInt64) async throws {
    guard let input = active else { return }
    do {
      try await input.feed(samples, sampleRate: sampleRate, positionMs: positionMs)
    } catch is CancellationError {
      if Task.isCancelled { throw CancellationError() }
      // Detector failed while waiting for queue space; captions continue.
    } catch {
      fail(error)
    }
  }

  private func report(_ report: SpeakerReport) {
    lock.withLock {
      switch state {
      case .starting, .active, .finishing:
        consumer.addSpeaker(report)
      case .failed, .stopped:
        return
      }
    }
  }

  private func fail(_ error: any Error) {
    let work: (input: (any SpeakerInput)?, notify: Bool) = lock.withLock {
      switch state {
      case .starting:
        state = .failed
        return (nil, true)
      case .active(let input), .finishing(let input):
        state = .failed
        return (input, true)
      case .failed, .stopped:
        return (nil, false)
      }
    }
    guard work.notify else { return }
    work.input?.cancel()
    consumer.speakerDetectionStopped()
    journal.captureStatus("Speaker colours stopped. Captions continue. \(error.localizedDescription)")
  }

  func finish(drain: Bool, timeout: TimeInterval, cancel: EventJournal? = nil) {
    let input: (any SpeakerInput)? = lock.withLock {
      guard case .active(let input) = state else {
        state = .stopped
        return nil
      }
      state = drain ? .finishing(input) : .stopped
      return input
    }
    guard let input else { return }
    guard drain else {
      input.cancel()
      return
    }
    do {
      if try LiveSession.blockingWait(timeout, cancel: cancel, { await input.finish() }) == nil {
        lock.withLock { state = .stopped }
        input.cancel()
        consumer.speakerDetectionStopped()
        journal.captureStatus("Speaker colours did not finish in time. Captions are saved.")
        return
      }
    } catch {
      lock.withLock { state = .stopped }
      input.cancel()
      if !journal.isCancelled {
        consumer.speakerDetectionStopped()
        journal.captureStatus("Speaker cleanup failed. \(error.localizedDescription)")
      }
      return
    }
    lock.withLock { state = .stopped }
  }
}

extension LiveSession {
  /// Only the blocking capture worker calls this. Async work runs on the Swift executor.
  /// Late results belong only to this wait and cannot resume a later operation.
  static func blockingWait<T: Sendable>(
    _ seconds: TimeInterval, cancel: EventJournal? = nil,
    _ work: @escaping @Sendable () async throws -> T
  ) throws -> T? {
    let result = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    let task = Task.detached(priority: .userInitiated) {
      do { let value = try await work(); result.withLock { $0 = .success(value) } }
      catch { result.withLock { $0 = .failure(error) } }
      done.signal()
    }
    defer { task.cancel() }
    let deadline = Date().addingTimeInterval(seconds)
    while true {
      if let completed = result.withLock({ $0 }) { return try completed.get() }
      try cancel?.checkCancellation()
      if Date() >= deadline { return nil }
      // The short slice keeps the cancel check alive; the signal ends the wait at once.
      _ = done.wait(timeout: .now() + .milliseconds(5))
    }
  }
}
