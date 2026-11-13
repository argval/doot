/// A hosted engine has one open caption. Calls arrive in speech order.
protocol CaptionSink: Sendable {
  func partial(source: String, translation: String)
  func finish(source: String, translation: String, startMs: UInt64, endMs: UInt64)
}

/// Keeps final translations in order and coalesces drafts without delaying speech input.
/// translating → transcribing on a timeout or full backlog; either → stopped.
actor AppleCaptionPipeline {
  typealias Translator = @Sendable (String) async throws -> String

  private struct Final {
    let text: String
    let startMs: UInt64
    let endMs: UInt64
  }

  private enum State { case transcribing, translating, stopped }
  private let sink: any CaptionSink
  private let translator: Translator?
  private let onError: @Sendable (any Error) -> Void
  private var state: State
  private var revision: UInt64 = 0
  private var latest: String?
  private var finals: [Final] = []
  private var finalTask: Task<Void, Never>?
  private var partialTask: Task<Void, Never>?
  private var generation: UInt64 = 0
  static let maximumFinals = 32

  init(sink: any CaptionSink, translator: Translator? = nil,
       onError: @escaping @Sendable (any Error) -> Void) {
    self.sink = sink
    self.translator = translator
    self.onError = onError
    state = translator == nil ? .transcribing : .translating
  }

  func speechPartial(_ text: String) {
    guard state != .stopped else { return }
    revision &+= 1
    latest = text
    guard finalTask == nil else { return }
    sink.partial(source: text, translation: "")
    startPartial()
  }

  func speechFinal(_ text: String, startMs: UInt64, endMs: UInt64) {
    guard state != .stopped else { return }
    revision &+= 1
    latest = nil
    guard state == .translating else {
      sink.finish(source: text, translation: "", startMs: startMs, endMs: endMs)
      return
    }
    if finals.count >= Self.maximumFinals {
      onError(SessionError.failed("Apple translation fell behind. Captions show original speech for this capture."))
      finishPending(disableTranslation: true)
      sink.finish(source: text, translation: "", startMs: startMs, endMs: endMs)
      return
    }
    finals.append(Final(text: text, startMs: startMs, endMs: endMs))
    if finalTask == nil { finalTask = Task { await translateFinals() } }
  }

  /// Waits for accepted translations. Stop speech input before calling this to drain a session.
  func flush() async {
    while let task = finalTask ?? partialTask { await task.value }
  }

  /// File import calls this after each chunk: a file can make finished lines faster than the
  /// translator takes them, and a full backlog would switch translation off.
  func waitForCapacity() async {
    while state == .translating, finals.count >= Self.maximumFinals / 2, let task = finalTask { await task.value }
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

  /// Ends pending translations as original speech. Late results cannot change later captions.
  func finishPending(disableTranslation: Bool = false) {
    if disableTranslation, state != .stopped { state = .transcribing }
    generation &+= 1
    revision &+= 1
    finalTask?.cancel()
    partialTask?.cancel()
    finalTask = nil
    partialTask = nil
    for final in finals {
      sink.finish(source: final.text, translation: "", startMs: final.startMs, endMs: final.endMs)
    }
    finals.removeAll()
    latest = nil
  }

  private func startPartial() {
    guard partialTask == nil, latest != nil, state == .translating else { return }
    partialTask = Task { await translatePartials() }
  }

  private func translatePartials() async {
    guard let translator else { return }
    let generation = generation
    while state == .translating, finalTask == nil, let text = latest {
      let version = revision
      do {
        let translated = try await translator(text)
        guard state == .translating, self.generation == generation else { return }
        if version == revision, finalTask == nil {
          sink.partial(source: text, translation: translated)
        }
      } catch {
        guard state == .translating, self.generation == generation else { return }
        if version == revision { onError(error) }
      }
      if version == revision { break }
    }
    partialTask = nil
  }

  private func translateFinals() async {
    guard let translator else { return }
    let generation = generation
    while state == .translating, !finals.isEmpty {
      let final = finals[0]
      let translated: String
      do { translated = try await translator(final.text) }
      catch {
        guard state == .translating, self.generation == generation else { return }
        onError(error)
        translated = ""
      }
      guard state == .translating, self.generation == generation else { return }
      finals.removeFirst()
      sink.finish(source: final.text, translation: translated, startMs: final.startMs, endMs: final.endMs)
    }
    finalTask = nil
    if state == .translating, let latest {
      sink.partial(source: latest, translation: "")
      startPartial()
    }
  }
}
