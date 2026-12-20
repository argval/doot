/// A hosted engine has one open caption and a FIFO queue of finished captions awaiting
/// translation. Calls arrive in speech order.
protocol CaptionSink: Sendable {
  func partial(source: String, translation: String, range: SpeechTimeRange?)
  func partial(source: String, translation: String)
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64)
  func translationPending(source: String, startMs: UInt64, endMs: UInt64)
  func translationReady(translation: String)
}

extension CaptionSink {
  func partial(source: String, translation: String, range: SpeechTimeRange?) {
    partial(source: source, translation: translation)
  }
}

/// Emits speech immediately, resolves final translations in FIFO order, and coalesces drafts.
/// translating → transcribing on a timeout or full backlog; either → stopped.
actor AppleCaptionPipeline {
  typealias Translator = @Sendable (String) async throws -> String

  private enum State {
    case transcribing
    case translating(Translator)
    case stopped
  }

  private let sink: any CaptionSink
  private let onError: @Sendable (any Error) -> Void
  private var state: State
  private var revision: UInt64 = 0
  private var latest: String?
  private var finals: [String] = []
  private var finalTask: Task<Void, Never>?
  private var partialTask: Task<Void, Never>?
  private var generation: UInt64 = 0
  static let maximumFinals = 32

  init(sink: any CaptionSink, translator: Translator? = nil,
       onError: @escaping @Sendable (any Error) -> Void) {
    self.sink = sink
    self.onError = onError
    state = translator.map(State.translating) ?? .transcribing
  }

  /// Forwards source speech immediately, even while earlier final translations are in flight.
  func speechPartial(_ text: String, range: SpeechTimeRange? = nil) {
    guard !isStopped else { return }
    revision &+= 1
    latest = text
    sink.partial(source: text, translation: "", range: range)
    if finalTask == nil { startPartial() }
  }

  /// Closes the source caption immediately and queues its translation in FIFO order.
  func speechFinal(_ text: String, startMs: UInt64, endMs: UInt64) {
    guard !isStopped else { return }
    revision &+= 1
    latest = nil
    guard isTranslating else {
      sink.finish(source: text, translation: "", startMs: startMs, endMs: endMs)
      return
    }
    if finals.count >= Self.maximumFinals {
      onError(SessionError.failed("Apple translation fell behind. Captions show original speech for this capture."))
      finishPending(disableTranslation: true)
      sink.finish(source: text, translation: "", startMs: startMs, endMs: endMs)
      return
    }
    sink.translationPending(source: text, startMs: startMs, endMs: endMs)
    finals.append(text)
    if finalTask == nil {
      let generation = generation
      finalTask = Task { await translateFinals(generation: generation) }
    }
  }

  /// Waits for accepted translations. Stop speech input before calling this to drain a session.
  func flush() async {
    while let task = finalTask ?? partialTask { await task.value }
  }

  /// File import calls this after each chunk: a file can make finished lines faster than the
  /// translator takes them, and a full backlog would switch translation off.
  func waitForCapacity() async {
    while isTranslating, finals.count >= Self.maximumFinals / 2, let task = finalTask { await task.value }
  }

  func stop() {
    state = .stopped
    generation &+= 1
    revision &+= 1
    latest = nil
    finals.removeAll()
    finalTask?.cancel()
    partialTask?.cancel()
    finalTask = nil
    partialTask = nil
  }

  /// Resolves pending translations as untranslated so late results cannot change later captions.
  func finishPending(disableTranslation: Bool = false) {
    if disableTranslation, !isStopped { state = .transcribing }
    generation &+= 1
    revision &+= 1
    finalTask?.cancel()
    partialTask?.cancel()
    finalTask = nil
    partialTask = nil
    let pendingCount = finals.count
    finals.removeAll()
    latest = nil
    for _ in 0..<pendingCount {
      sink.translationReady(translation: "")
    }
  }

  private var isStopped: Bool {
    if case .stopped = state { return true }
    return false
  }

  private var isTranslating: Bool {
    if case .translating = state { return true }
    return false
  }

  private func startPartial() {
    guard partialTask == nil, latest != nil, isTranslating else { return }
    let generation = generation
    partialTask = Task { await translatePartials(generation: generation) }
  }

  private func translatePartials(generation: UInt64) async {
    while case .translating(let translator) = state, self.generation == generation,
      finalTask == nil, let text = latest {
      let version = revision
      do {
        let translated = try await translator(text)
        guard isTranslating, self.generation == generation else { return }
        if version == revision, finalTask == nil {
          sink.partial(source: text, translation: translated)
        }
      } catch {
        guard isTranslating, self.generation == generation else { return }
        if version == revision { onError(error) }
      }
      if version == revision { break }
    }
    if self.generation == generation { partialTask = nil }
  }

  private func translateFinals(generation: UInt64) async {
    while case .translating(let translator) = state, self.generation == generation, !finals.isEmpty {
      let text = finals[0]
      let translated: String
      do { translated = try await translator(text) }
      catch {
        guard isTranslating, self.generation == generation else { return }
        onError(error)
        translated = ""
      }
      guard isTranslating, self.generation == generation else { return }
      finals.removeFirst()
      sink.translationReady(translation: translated)
    }
    guard self.generation == generation else { return }
    finalTask = nil
    if isTranslating, latest != nil { startPartial() }
  }
}
