import DootCore
import Foundation
import os
@preconcurrency import Translation

/// The hosted engine as the Apple route uses it. Tests pass a fake.
protocol HostedCaptions: CaptionSink {
  func addCue(text: String, atMs: UInt64)
  func addSpeaker(speaker: UInt8, startMs: UInt64, endMs: UInt64)
  func speakersCovered(throughMs: UInt64)
  func speakerDetectionStopped()
  func stop()
}

extension HostedEngine: HostedCaptions {}

/// Speech recognition at one fixed sample rate. Event times count from the first pushed sample.
/// `AppleSpeechSession` is the real one; tests pass a fake.
protocol SpeechInput: Sendable {
  /// Never blocks. A full queue drops the oldest audio.
  func push(_ samples: [Float])
  func feed(_ samples: [Float], positionMs: UInt64) async throws
  /// Turns the last words into final results. Errors also reach the session's `onError`.
  func finish() async throws
  func cancel() async
}

extension SpeechInput {
  func feed(_ samples: [Float], positionMs: UInt64) async throws { push(samples) }
}

@available(macOS 26, *)
extension AppleSpeechSession: SpeechInput {}

/// The Apple on-device route: audio → `SpeechInput` → `AppleCaptionPipeline` → hosted engine.
/// A pause or a new sample rate ends the speech session. The next session starts at a later time
/// offset, so caption times keep increasing in the same History session. Nothing is sent or billed.
final class AppleRouteConsumer: CaptureConsumer, @unchecked Sendable {
  typealias SpeechFactory = @Sendable (
    _ sampleRate: UInt32, _ onEvent: @escaping @Sendable (AppleSpeechEvent) -> Void,
    _ onError: @escaping @Sendable (any Error) -> Void
  ) async throws -> any SpeechInput

  /// What the route must do. Each change schedules one serial `step` that moves the speech
  /// session toward it. listen ⇄ pause; listen(rate) → listen(new rate); any → fail or stop.
  enum Goal: Equatable { case listen(UInt32), pause(UInt32), fail(String), stop }

  private struct Session {
    let input: any SpeechInput
    let rate: UInt32
    let generation: UInt64
    let output: SpeechGate
    let offsetMs: UInt64
    var pushedFrames: UInt64 = 0
  }

  /// Speech events in speech order, plus barriers that `drain` waits for.
  private enum Forward: Sendable {
    case partial(String, range: SpeechTimeRange?)
    case final(String, startMs: UInt64, endMs: UInt64)
    case barrier(@Sendable () -> Void)
  }

  /// One wait for speech or translation inside a step.
  static let stepTimeout = 3.0
  /// `stop` waits this long for the last words, then finishes the open caption as it is.
  static let stopTimeout: TimeInterval = 4

  private let lock = NSLock()
  private var goal: Goal
  /// The session that takes audio now. `nil` drops audio: paused, switching, failed, or stopped.
  private var accepting: Session?
  /// The running session. Only `begin` and `step` set it.
  private var current: Session?
  private var lastStep: Task<Void, Never>?
  private var generation: UInt64 = 0
  private let started: ContinuousClock.Instant
  private let fileTime: OSAllocatedUnfairLock<UInt64>?
  private let hosted: any HostedCaptions
  private let captions: OpenCaption
  private let pipeline: AppleCaptionPipeline
  private let makeSpeech: SpeechFactory
  private let status: @Sendable (String) -> Void
  private let forward: AsyncStream<Forward>.Continuation
  private let stepTimeout: Double

  init(
    rate: UInt32, hosted: any HostedCaptions, translator: AppleCaptionPipeline.Translator?,
    status: @escaping @Sendable (String) -> Void, stepTimeout: Double = AppleRouteConsumer.stepTimeout,
    file: Bool = false,
    makeSpeech: @escaping SpeechFactory
  ) {
    goal = .listen(rate)
    self.hosted = hosted
    self.status = status
    self.makeSpeech = makeSpeech
    self.stepTimeout = stepTimeout
    let started = ContinuousClock.now
    self.started = started
    let fileTime = file ? OSAllocatedUnfairLock<UInt64>(initialState: 0) : nil
    self.fileTime = fileTime
    captions = OpenCaption(hosted: hosted) { fileTime?.withLock { $0 } ?? Self.milliseconds(since: started) }
    let pipeline = AppleCaptionPipeline(sink: captions, translator: translator) { error in
      status("Apple could not translate a line. \(error.localizedDescription)")
    }
    self.pipeline = pipeline
    // Speech events are few per second and the pipeline takes them at once, so 256 is far ahead.
    let (stream, forward) = AsyncStream<Forward>.makeStream(bufferingPolicy: .bufferingOldest(256))
    self.forward = forward
    Task {
      for await item in stream {
        switch item {
        case .partial(let text, let range): await pipeline.speechPartial(text, range: range)
        case .final(let text, let start, let end): await pipeline.speechFinal(text, startMs: start, endMs: end)
        case .barrier(let done): done()
        }
      }
    }
  }

  /// Audio time in ms since the capture started. Cues and new speech sessions use it.
  var elapsedMs: UInt64 { fileTime?.withLock { $0 } ?? Self.milliseconds(since: started) }

  /// Opens the first speech session. The capture worker waits for it before audio flows.
  func begin() async throws {
    guard case .listen(let rate) = lock.withLock({ goal }) else { return }
    try await open(rate)
  }

  /// Apple has no connection to wait for: the route is ready once `begin` returns.
  func ready() throws -> Bool {
    try lock.withLock {
      if case .fail(let message) = goal { throw SessionError.failed(message) }
      return accepting != nil
    }
  }

  func push(_ samples: [Float], sampleRate: UInt32) throws {
    _ = try pushWithPosition(samples, sampleRate: sampleRate)
  }

  func pushCapturedForSpeakers(_ samples: [Float], sampleRate: UInt32, ageNs: UInt64) throws -> SpeakerAudioDelivery {
    guard let positionMs = try pushWithPosition(samples, sampleRate: sampleRate) else { return .skip }
    return .timed(positionMs: positionMs)
  }

  /// Pushes live audio to the active speech session and returns its start position on the Apple
  /// speech timeline, or `nil` when audio was dropped during a pause or session restart.
  private func pushWithPosition(_ samples: [Float], sampleRate: UInt32) throws -> UInt64? {
    let accepted: (input: any SpeechInput, positionMs: UInt64)? = try lock.withLock {
      switch goal {
      case .fail(let message): throw SessionError.failed(message)
      case .listen(let rate) where rate != sampleRate:
        goal = .listen(sampleRate)
        generation &+= 1
        accepting = nil
        scheduleLocked()
      case .pause(let rate) where rate != sampleRate: goal = .pause(sampleRate)
      default: break
      }
      guard var active = accepting, active.rate == sampleRate else { return nil }
      let positionMs = active.offsetMs + UInt64((Double(active.pushedFrames) * 1_000 / Double(sampleRate)).rounded())
      active.pushedFrames += UInt64(samples.count)
      accepting = active
      return (active.input, positionMs)
    }
    guard let accepted else { return nil }
    accepted.input.push(samples)
    return accepted.positionMs
  }

  func addCue(_ text: String) { hosted.addCue(text: text, atMs: elapsedMs) }
  func addCue(_ text: String, atMs: UInt64) { hosted.addCue(text: text, atMs: atMs) }

  func addSpeaker(_ report: SpeakerReport) {
    switch report {
    case .timedTurn(let speaker, let startMs, let endMs):
      hosted.addSpeaker(speaker: speaker, startMs: startMs, endMs: endMs)
    case .timedCovered(let throughMs):
      hosted.speakersCovered(throughMs: throughMs)
    case .turn, .covered:
      break
    }
  }

  func speakerDetectionStopped() { hosted.speakerDetectionStopped() }

  /// File input waits for capacity. The speech session keeps the file clock across pauses.
  func feed(_ chunk: MediaFileReader.Chunk) async throws {
    let input = try lock.withLock {
      if case .fail(let message) = goal { throw SessionError.failed(message) }
      guard let input = accepting?.input else { throw SessionError.cancelled }
      return input
    }
    fileTime?.withLock { $0 = chunk.positionMs }
    do { try await input.feed(chunk.samples, positionMs: chunk.positionMs) } catch is CancellationError {
      // A speech failure cancels the waiting feed. Report that failure, not the cancellation.
      if case .fail(let message) = lock.withLock({ goal }) { throw SessionError.failed(message) }
      throw CancellationError()
    }
    fileTime?.withLock { $0 = chunk.positionMs + UInt64(chunk.samples.count) / 16 }
    await drain()
    await pipeline.waitForCapacity()
  }

  /// Never blocks: the speech session ends or starts in a later step.
  func setPaused(_ paused: Bool) {
    guard fileTime == nil else { return }
    lock.withLock {
      switch (goal, paused) {
      case (.listen(let rate), true):
        goal = .pause(rate)
        generation &+= 1
        accepting = nil
      case (.pause(let rate), false): goal = .listen(rate)
      default: return
      }
      scheduleLocked()
    }
  }

  func sentSeconds() -> Double { 0 }

  /// Flushes the last words, then closes History. Waits at most `stopTimeout`.
  func stop() {
    let last: Task<Void, Never>? = lock.withLock {
      guard goal != .stop else { return nil }
      goal = .stop
      accepting = nil
      return scheduleLocked()
    }
    guard let last else { return }
    do {
      if try LiveSession.blockingWait(Self.stopTimeout, { await last.value }) == nil {
        status("Apple captions did not finish in time. The last words may be missing.")
        let output = lock.withLock { current?.output }
        output?.close()
        last.cancel()
      }
    } catch { status("Apple captions could not finish. \(error.localizedDescription)") }
    do {
      let cleaned: Void? = try LiveSession.blockingWait(0.5) {
        await self.pipeline.finishPending()
        await self.pipeline.stop()
      }
      if cleaned == nil {
        status("Apple caption cleanup did not finish in time. The last words may be missing.")
      }
    } catch { status("Apple caption cleanup failed. \(error.localizedDescription)") }
    captions.finishOpen()
    hosted.stop()
    forward.finish()
  }

  /// Must hold `lock`. Steps run one after another, so session changes never overlap.
  @discardableResult
  private func scheduleLocked() -> Task<Void, Never> {
    if let lastStep { return lastStep }
    let next = Task {
      while true {
        let requested = self.lock.withLock { (self.goal, self.generation) }
        await self.step()
        let done = self.lock.withLock {
          guard self.goal == requested.0, self.generation == requested.1 else { return false }
          self.lastStep = nil
          return true
        }
        if done { return }
      }
    }
    lastStep = next
    return next
  }

  /// Ends the session when the goal no longer wants it, then opens one when the goal is listen.
  private func step() async {
    let (goal, session, generation) = lock.withLock { (self.goal, current, self.generation) }
    var rate: UInt32?
    if case .listen(let wanted) = goal { rate = wanted }
    if let session, session.rate != rate || session.generation != generation {
      await end(session)
      lock.withLock { current = nil }
    }
    guard let rate, lock.withLock({ current == nil && self.goal == .listen(rate) }), !Task.isCancelled else { return }
    do { try await open(rate) } catch { fail("Apple speech could not start again. \(error.localizedDescription)") }
  }

  private func open(_ rate: UInt32) async throws {
    let forward = forward
    let generation = lock.withLock { generation }
    let output = SpeechGate(offset: fileTime == nil ? max(elapsedMs, captions.lastEndMs) : 0)
    let input = try await makeSpeech(rate, { [weak self] event in
      output.perform { offset in
        let item: Forward = switch event {
        case .speechPartial(let text, let range): .partial(text, range: range?.offset(by: offset))
        case .speechFinal(let text, let start, let end): .final(text, startMs: start + offset, endMs: end + offset)
        }
        if case .dropped = forward.yield(item) { self?.fail("Apple captions fell behind. Start again.") }
      }
    }, { [weak self] error in output.perform { _ in self?.fail("Apple speech stopped. \(error.localizedDescription)") } })
    let alignedOffset = fileTime == nil ? max(elapsedMs, captions.lastEndMs) : 0
    output.align(at: alignedOffset)
    let kept = lock.withLock {
      guard goal != .stop else { return false }
      current = Session(input: input, rate: rate, generation: generation, output: output, offsetMs: alignedOffset)
      if goal == .listen(rate), self.generation == generation { accepting = current }
      return true
    }
    if !kept { output.close(); await input.cancel() }
  }

  /// Ends one speech session: its last words become finals, translations finish, and a caption
  /// without a final is finished as it is. Each wait is bounded.
  private func end(_ session: Session) async {
    let status = status
    if await !Self.within(stepTimeout, {
      do { try await session.input.finish() }
      catch { status("Apple speech could not finish. \(error.localizedDescription)") }
    }) {
      session.output.close()
      Task { await session.input.cancel() }
      status("Apple speech did not finish in time. The last words may be missing.")
    }
    session.output.close()
    await drain()
    if await !Self.within(stepTimeout, { await self.pipeline.flush() }) {
      status("Apple translation did not finish in time. Captions show original speech for this capture.")
      await pipeline.finishPending(disableTranslation: true)
    }
    captions.finishOpen()
  }

  /// Waits until every earlier speech event has reached the pipeline.
  private func drain() async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      if case .enqueued = forward.yield(.barrier { done.resume() }) { return }
      done.resume()
    }
  }

  /// Keeps the first failure. The next `push` throws it and the capture ends with Retry.
  private func fail(_ message: String) {
    lock.withLock {
      switch goal {
      case .stop, .fail: return
      default:
        goal = .fail(message)
        accepting = nil
      }
    }
  }

  private static func milliseconds(since start: ContinuousClock.Instant) -> UInt64 {
    UInt64(max(0, (ContinuousClock.now - start) / .milliseconds(1)))
  }

  /// Runs `work` and returns false when it does not end within `seconds`. Late work is cancelled.
  static func within(_ seconds: Double, _ work: @escaping @Sendable () async -> Void) async -> Bool {
    await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
      let resumed = OSAllocatedUnfairLock(initialState: false)
      let resume: @Sendable (Bool) -> Void = { value in
        let first = resumed.withLock { (flag: inout Bool) -> Bool in
          defer { flag = true }
          return !flag
        }
        if first { done.resume(returning: value) }
      }
      let task = Task { await work(); resume(true) }
      Task {
        try? await Task.sleep(for: .seconds(seconds))
        task.cancel()
        resume(false)
      }
    }
  }
}

/// Closes speech callbacks synchronously before a timed-out session can be replaced.
private final class SpeechGate: @unchecked Sendable {
  private enum State { case open, closed }
  private let lock = NSLock()
  private var state = State.open
  private var offset: UInt64
  init(offset: UInt64) { self.offset = offset }
  func align(at milliseconds: UInt64) { lock.withLock { offset = milliseconds } }
  func perform(_ body: (UInt64) -> Void) { lock.withLock { if state == .open { body(offset) } } }
  func close() { lock.withLock { state = .closed } }
}

/// Passes captions to the hosted engine and keeps the open one, so a pause or stop can finish a
/// caption that never got a final result. The hosted engine needs `finish` before `stop`.
private final class OpenCaption: CaptionSink, @unchecked Sendable {
  private enum Timing {
    case audio(SpeechTimeRange)
    case clock(startMs: UInt64)
  }

  private struct Draft {
    var source: String
    var translation: String
    var timing: Timing
  }

  private let lock = NSLock()
  private let hosted: any HostedCaptions
  private let clock: @Sendable () -> UInt64
  private var open: Draft?
  private var lastEnd: UInt64 = 0

  init(hosted: any HostedCaptions, clock: @escaping @Sendable () -> UInt64) {
    self.hosted = hosted
    self.clock = clock
  }

  /// The end of the latest finished caption. A new speech session starts after it.
  var lastEndMs: UInt64 { lock.withLock { lastEnd } }

  func partial(source: String, translation: String, range: SpeechTimeRange?) {
    lock.withLock {
      let timing: Timing
      if let range {
        timing = .audio(range)
      } else if let existing = open?.timing {
        timing = existing
      } else {
        timing = .clock(startMs: max(clock(), lastEnd))
      }
      open = Draft(source: source, translation: translation, timing: timing)
      hosted.partial(source: source, translation: translation)
    }
  }

  func partial(source: String, translation: String) {
    partial(source: source, translation: translation, range: nil)
  }

  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64) {
    lock.withLock {
      open = nil
      lastEnd = max(lastEnd, endMs)
      hosted.finish(source: source, translation: translation, startMs: startMs, endMs: endMs)
    }
  }

  func translationPending(source: String, startMs: UInt64, endMs: UInt64) {
    lock.withLock {
      open = nil
      lastEnd = max(lastEnd, endMs)
      hosted.translationPending(source: source, startMs: startMs, endMs: endMs)
    }
  }

  func translationReady(translation: String) {
    lock.withLock {
      hosted.translationReady(translation: translation)
    }
  }

  func finishOpen() {
    lock.withLock {
      guard let caption = open else { return }
      open = nil
      let startMs: UInt64
      let endMs: UInt64
      switch caption.timing {
      case .audio(let range):
        startMs = range.startMs
        endMs = max(range.startMs, range.endMs)
      case .clock(let start):
        startMs = start
        endMs = max(clock(), start)
      }
      lastEnd = max(lastEnd, endMs)
      hosted.finish(source: caption.source, translation: caption.translation, startMs: startMs, endMs: endMs)
    }
  }
}

/// Apple language codes, including scripts and regions when the platform distinguishes them.
struct AppleLanguageChoices: Equatable {
  var speech: Set<String>
  var translation: Set<String>
}

/// What the Setup page shows for the chosen Apple languages.
@available(macOS 26, *)
struct AppleLanguageReport: Equatable {
  var speech: AppleLanguages.Availability
  /// `nil` when translation is off.
  var translation: AppleLanguages.Availability?
  var needsDownload: Bool { speech == .supported || translation == .supported }
}

/// Builds the Apple route for the capture loop. The checks run before capture starts, so missing
/// languages fail at once with a Settings recovery. Nothing here downloads a language.
@available(macOS 26, *)
enum AppleRoute {
  static func prepare(
    _ settings: HostedSettings, journal: EventJournal, file: Bool = false,
    progress: @escaping @Sendable (String) -> Void
  ) throws -> (UInt32) throws -> CaptureConsumer {
    progress("Checking Apple languages…")
    let translator: AppleTranslator? = try wait(journal, "Apple languages did not answer within 15 seconds. Start again.") {
      try await check(settings)
      guard let target = settings.dstLang, target != settings.srcLang else { return nil }
      return try await AppleTranslator(source: settings.srcLang, target: target)
    }
    let translate: AppleCaptionPipeline.Translator?
    if let translator { translate = { try await translator.translate($0) } }
    else { translate = nil }
    return { rate in
      progress("Starting Apple speech…")
      let hosted = try HostedEngine(settings: settings, listener: journal)
      let consumer = AppleRouteConsumer(
        rate: rate, hosted: hosted, translator: translate, status: { journal.captureStatus($0) }, file: file
      ) { rate, onEvent, onError in
        try await AppleSpeechSession(language: settings.srcLang, sampleRate: Double(rate), onEvent: onEvent, onError: onError)
      }
      do {
        try wait(journal, "Apple speech did not start within 15 seconds. Start again.") { try await consumer.begin() }
      } catch {
        consumer.stop()
        throw error
      }
      return consumer
    }
  }

  /// Fails with a Settings recovery when a language is missing or not supported.
  static func check(_ settings: HostedSettings) async throws {
    guard settings.srcLang != "auto" else {
      throw SessionError.settings("Choose a speech language in Setup. Apple captions cannot detect the language.")
    }
    let report = try await self.report(source: settings.srcLang, target: settings.dstLang)
    try validate(settings, report: report)
  }

  /// Checks a report without starting capture or requesting a download.
  static func validate(_ settings: HostedSettings, report: AppleLanguageReport) throws {
    let source = CaptionLanguage(id: settings.srcLang).label
    switch report.speech {
    case .installed: break
    case .supported: throw SessionError.settings("Download the Apple speech language for \(source) in Setup, then start again.")
    case .unsupported: throw SessionError.settings("Apple speech does not support \(source) on this Mac. Choose another language in Setup.")
    }
    let target = CaptionLanguage(id: settings.dstLang ?? "").label
    switch report.translation {
    case .installed?, nil: break
    case .supported?: throw SessionError.settings("Download the Apple translation from \(source) to \(target) in Setup, then start again.")
    case .unsupported?: throw SessionError.settings("Apple cannot translate \(source) to \(target). Choose other languages or turn off translation.")
    }
  }

  /// Checks the speech language and, when `target` differs from `source`, the translation pair.
  static func report(source: String, target: String?) async throws -> AppleLanguageReport {
    let speech = try await AppleLanguages.speech(source)
    guard let target, target != source else { return AppleLanguageReport(speech: speech) }
    return AppleLanguageReport(speech: speech, translation: try await AppleLanguages.translation(source: source, target: target))
  }

  /// Keeps script and region distinctions, such as Traditional Chinese and British English.
  static func choices() async -> AppleLanguageChoices {
    let speech = await AppleLanguages.supportedSpeechLocales().map { $0.language.minimalIdentifier }
    let translation = await LanguageAvailability().supportedLanguages.map { $0.minimalIdentifier }
    return AppleLanguageChoices(speech: Set(speech), translation: Set(translation))
  }

  /// Waits for `work` on the capture worker. Apple's own errors ask for a change in Settings.
  private static func wait<T: Sendable>(
    _ journal: EventJournal, _ timeout: String, _ work: @escaping @Sendable () async throws -> T
  ) throws -> T {
    do {
      guard let value = try LiveSession.blockingWait(15, cancel: journal, work) else {
        throw SessionError.failed(timeout)
      }
      return value
    } catch let error as AppleServiceError {
      throw SessionError.settings(error.localizedDescription)
    }
  }
}
