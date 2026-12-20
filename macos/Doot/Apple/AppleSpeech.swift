import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Speech
@preconcurrency import Translation

@available(macOS 26, *)
enum AppleServiceError: LocalizedError {
  case autoLanguage, unsupportedLanguage(String), missingSpeech(String), missingTranslation
  case audioFormat, audioChunk, translationDownloadSession

  var errorDescription: String? {
    switch self {
    case .autoLanguage: return "Choose an explicit Apple language. Auto detect is not supported."
    case .unsupportedLanguage(let language): return "Apple does not support this language: \(language)."
    case .missingSpeech(let language): return "Download the Apple speech assets for \(language) in Settings first."
    case .missingTranslation: return "This Apple translation pair is not installed. Download it in Settings first."
    case .audioFormat: return "Apple speech could not prepare the audio format."
    case .audioChunk: return "Supply mono audio in chunks of at most one second."
    case .translationDownloadSession: return "Use a session from SwiftUI translationTask to download Apple translation languages."
    }
  }
}

/// Availability checks never download assets. Download methods are for an explicit Settings action.
@available(macOS 26, *)
enum AppleLanguages {
  enum Availability: Sendable { case unsupported, supported, installed }

  static func language(_ code: String) throws -> Locale.Language {
    let code = code.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
    guard code.lowercased() != "auto" else { throw AppleServiceError.autoLanguage }
    let parts = code.split(separator: "-", omittingEmptySubsequences: false)
    guard let first = parts.first, (2...8).contains(first.count),
      first.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
      parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.count <= 8 && $0.utf8.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
      } }) else { throw AppleServiceError.unsupportedLanguage(code) }
    return Locale.Language(identifier: code)
  }

  static func supportedSpeechLocales() async -> [Locale] {
    guard SpeechTranscriber.isAvailable else { return [] }
    return await SpeechTranscriber.supportedLocales.sorted { $0.identifier < $1.identifier }
  }

  static func speechLocale(_ code: String) async throws -> Locale? {
    let language = try language(code)
    guard SpeechTranscriber.isAvailable else { return nil }
    let locale = Locale(identifier: language.maximalIdentifier)
    if let preferred = await SpeechTranscriber.supportedLocale(equivalentTo: locale) { return preferred }
    return await supportedSpeechLocales().first {
      $0.language.languageCode == language.languageCode && $0.language.script == language.script
    }
  }

  static func speech(_ code: String) async throws -> Availability {
    guard let locale = try await speechLocale(code) else { return .unsupported }
    let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
    switch await AssetInventory.status(forModules: [module]) {
    case .installed: return .installed
    case .unsupported: return .unsupported
    default: return .supported
    }
  }

  static func translation(source: String, target: String) async throws -> Availability {
    let source = try language(source), target = try language(target)
    switch await LanguageAvailability().status(from: source, to: target) {
    case .installed: return .installed
    case .supported: return .supported
    case .unsupported: return .unsupported
    @unknown default: return .unsupported
    }
  }

  static func downloadSpeech(_ code: String) async throws {
    guard let locale = try await speechLocale(code) else { throw AppleServiceError.unsupportedLanguage(code) }
    let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
      try await request.downloadAndInstall()
    }
  }

  static func translationDownloadConfiguration(source: String, target: String) throws -> TranslationSession.Configuration {
    TranslationSession.Configuration(source: try language(source), target: try language(target))
  }

  /// Pass the session supplied by SwiftUI translationTask. An installed-only session cannot download.
  @MainActor
  static func downloadTranslation(using session: TranslationSession) async throws {
    guard session.sourceLanguage != nil, session.targetLanguage != nil else { throw AppleServiceError.autoLanguage }
    guard session.canRequestDownloads else { throw AppleServiceError.translationDownloadSession }
    try await session.prepareTranslation()
  }
}

/// Audio time bounds in milliseconds relative to one speech session.
struct SpeechTimeRange: Equatable, Sendable {
  let startMs: UInt64
  let endMs: UInt64

  init(startMs: UInt64, endMs: UInt64) {
    self.startMs = startMs
    self.endMs = max(startMs, endMs)
  }

  /// Shifts both bounds by `offsetMs` to place them on the session timeline.
  func offset(by offsetMs: UInt64) -> Self {
    Self(startMs: startMs + offsetMs, endMs: endMs + offsetMs)
  }
}

/// Plain values, so it needs no availability check. Tests use it without Apple speech.
enum AppleSpeechEvent: Equatable, Sendable {
  case speechPartial(String, range: SpeechTimeRange? = nil)
  case speechFinal(String, startMs: UInt64, endMs: UInt64)
}

@available(macOS 26, *)
enum AppleSpeechTime {
  static func milliseconds(_ time: CMTime) -> UInt64 {
    let value = time.seconds * 1_000
    guard value.isFinite, value > 0 else { return 0 }
    return UInt64(min(value.rounded(), Double(UInt64.max).nextDown))
  }

  /// Converts a progressive result range to milliseconds when Apple reports valid audio bounds.
  static func rangeMilliseconds(_ range: CMTimeRange) -> SpeechTimeRange? {
    guard range.isValid, !range.isIndefinite,
      range.start.isNumeric, range.duration.isNumeric,
      CMTimeCompare(range.duration, .zero) >= 0
    else { return nil }
    let end = CMTimeRangeGetEnd(range)
    guard end.isNumeric else { return nil }
    let startMs = milliseconds(range.start)
    let endMs = max(startMs, milliseconds(end))
    guard endMs > 0 || CMTimeCompare(range.duration, .zero) > 0 else { return nil }
    return SpeechTimeRange(startMs: startMs, endMs: endMs)
  }
}

/// One fixed input rate per session. Push from the live worker; await feed for a lossless file import.
@available(macOS 26, *)
actor AppleSpeechSession {
  private enum State { case running, finishing, finished, cancelled }
  private nonisolated let queue: AudioChunkQueue
  private nonisolated let output: AppleSpeechOutput
  private nonisolated let maximumChunkFrames: Int
  private let analyzer: SpeechAnalyzer
  private let results: Task<Void, Error>
  private var state = State.running

  init(language: String, sampleRate: Double,
       onEvent: @escaping @Sendable (AppleSpeechEvent) -> Void,
       onError: @escaping @Sendable (any Error) -> Void) async throws {
    guard sampleRate.isFinite, (1...384_000).contains(sampleRate),
      let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
    else { throw AppleServiceError.audioFormat }
    guard let locale = try await AppleLanguages.speechLocale(language) else {
      throw AppleServiceError.unsupportedLanguage(language)
    }
    let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
    guard await AssetInventory.status(forModules: [module]) == .installed else {
      throw AppleServiceError.missingSpeech(language)
    }
    guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module], considering: source),
      let converter = AVAudioConverter(from: source, to: target) else { throw AppleServiceError.audioFormat }
    let queue = AudioChunkQueue()
    let output = AppleSpeechOutput(onEvent: onEvent, onError: onError)
    self.queue = queue
    self.output = output
    maximumChunkFrames = Int(sampleRate)
    let analyzer = SpeechAnalyzer(modules: [module])
    self.analyzer = analyzer
    let sequence = SpeechAudioSequence(worker: SpeechAudioConverter(queue: queue, source: source, target: target, converter: converter))
    let results = Task {
      do {
        for try await result in module.results {
          let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty else { continue }
          if result.isFinal {
            let start = AppleSpeechTime.milliseconds(result.range.start)
            let end = max(start, AppleSpeechTime.milliseconds(CMTimeRangeGetEnd(result.range)))
            output.emit(.speechFinal(text, startMs: start, endMs: end))
          } else {
            output.emit(.speechPartial(text, range: AppleSpeechTime.rangeMilliseconds(result.range)))
          }
        }
      } catch {
        if !Task.isCancelled { output.fail(error) }
        queue.cancel()
        throw error
      }
    }
    self.results = results
    do {
      try await analyzer.prepareToAnalyze(in: target)
      try await analyzer.start(inputSequence: sequence)
    } catch {
      output.close()
      queue.cancel()
      results.cancel()
      await analyzer.cancelAndFinishNow()
      throw error
    }
  }

  nonisolated var droppedFrames: UInt64 { queue.droppedFrames }

  nonisolated func push(_ samples: [Float]) {
    guard samples.count <= maximumChunkFrames else { output.fail(AppleServiceError.audioChunk); return }
    queue.push(samples)
  }

  nonisolated func feed(_ samples: [Float]) async throws {
    guard samples.count <= maximumChunkFrames else { throw AppleServiceError.audioChunk }
    try await queue.feed(samples)
  }

  /// File positions also preserve gaps before or between audio tracks.
  nonisolated func feed(_ samples: [Float], positionMs: UInt64) async throws {
    guard samples.count <= maximumChunkFrames else { throw AppleServiceError.audioChunk }
    try await queue.feed(samples, startFrame: UInt64(Double(positionMs) * Double(maximumChunkFrames) / 1_000))
  }

  func finish() async throws {
    guard state == .running else {
      if state == .cancelled { throw CancellationError() }
      try await results.value
      return
    }
    state = .finishing
    queue.finish()
    do {
      try await withTaskCancellationHandler {
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        try await results.value
        try Task.checkCancellation()
      } onCancel: {
        self.output.close()
        self.queue.cancel()
        Task { await self.cancel() }
      }
      guard state != .cancelled else { throw CancellationError() }
      state = .finished
      output.close()
    } catch {
      if !(error is CancellationError) { output.fail(error) }
      await cancel()
      throw error
    }
  }

  func cancel() async {
    state = .cancelled
    output.close()
    queue.cancel()
    results.cancel()
    await analyzer.cancelAndFinishNow()
  }

  deinit {
    output.close()
    queue.cancel()
    results.cancel()
    let analyzer = analyzer
    Task { await analyzer.cancelAndFinishNow() }
  }
}

/// The callback gate stops all output synchronously when a session is cancelled.
@available(macOS 26, *)
private final class AppleSpeechOutput: @unchecked Sendable {
  private enum State { case active, errorReported, closed }
  private let lock = NSRecursiveLock()
  private var state = State.active
  private let onEvent: @Sendable (AppleSpeechEvent) -> Void
  private let onError: @Sendable (any Error) -> Void

  init(onEvent: @escaping @Sendable (AppleSpeechEvent) -> Void, onError: @escaping @Sendable (any Error) -> Void) {
    self.onEvent = onEvent
    self.onError = onError
  }

  func emit(_ event: AppleSpeechEvent) { lock.withLock { if state != .closed { onEvent(event) } } }
  func fail(_ error: any Error) {
    lock.withLock {
      guard state == .active else { return }
      state = .errorReported
      onError(error)
    }
  }
  func close() { lock.withLock { state = .closed } }
}

@available(macOS 26, *)
private struct SpeechAudioSequence: AsyncSequence, Sendable {
  typealias Element = AnalyzerInput
  let worker: SpeechAudioConverter
  struct AsyncIterator: AsyncIteratorProtocol {
    let worker: SpeechAudioConverter
    mutating func next() async throws -> AnalyzerInput? { try await worker.next() }
  }
  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(worker: worker) }
}

/// Conversion happens only when the analyzer asks for input. No second queue can grow behind it.
/// Start times count whole output frames, because SpeechAnalyzer rejects a start even 1 ns early.
@available(macOS 26, *)
actor SpeechAudioConverter {
  private enum State { case reading, drained }
  private let queue: AudioChunkQueue
  private let source: AVAudioFormat
  private let target: AVAudioFormat
  private let converter: AVAudioConverter
  private var state = State.reading
  private var expectedFrame: UInt64 = 0
  private var outputFrame: Int64 = 0

  init(queue: AudioChunkQueue, source: AVAudioFormat, target: AVAudioFormat, converter: AVAudioConverter) {
    self.queue = queue
    self.source = source
    self.target = target
    self.converter = converter
  }

  func next() async throws -> AnalyzerInput? {
    while state == .reading {
      let chunk = await queue.next()
      try Task.checkCancellation()
      let buffer: AVAudioPCMBuffer?
      if let chunk {
        if chunk.startFrame != expectedFrame {
          converter.reset()
          // A gap moves time forward. Rounded file positions can point a few frames back; keep time.
          let gapFrame = Int64((Double(chunk.startFrame) * target.sampleRate / source.sampleRate).rounded(.up))
          outputFrame = max(outputFrame, gapFrame)
        }
        expectedFrame = chunk.startFrame + UInt64(chunk.samples.count)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(chunk.samples.count)),
          let data = pcm.floatChannelData else { throw AppleServiceError.audioFormat }
        pcm.frameLength = pcm.frameCapacity
        chunk.samples.withUnsafeBufferPointer { data[0].update(from: $0.baseAddress!, count: $0.count) }
        buffer = pcm
      } else {
        state = .drained
        buffer = nil
      }
      let capacity = buffer.map { Int(ceil(Double($0.frameLength) * target.sampleRate / source.sampleRate)) + 4_096 } ?? 4_096
      guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity)) else {
        throw AppleServiceError.audioFormat
      }
      var supplied = false
      var error: NSError?
      let status = converter.convert(to: converted, error: &error) { _, inputStatus in
        guard let buffer else { inputStatus.pointee = .endOfStream; return nil }
        if supplied { inputStatus.pointee = .noDataNow; return nil }
        supplied = true
        inputStatus.pointee = .haveData
        return buffer
      }
      if let error { throw error }
      guard status != .error else { throw AppleServiceError.audioFormat }
      if converted.frameLength > 0 {
        let time = CMTime(value: outputFrame, timescale: CMTimeScale(target.sampleRate))
        outputFrame += Int64(converted.frameLength)
        return AnalyzerInput(buffer: converted, bufferStartTime: time)
      }
    }
    return nil
  }
}

/// This initializer rejects uninstalled pairs; it never asks Apple to download languages.
@available(macOS 26, *)
actor AppleTranslator {
  private let session: TranslationSession

  init(source: String, target: String) async throws {
    guard try await AppleLanguages.translation(source: source, target: target) == .installed else {
      throw AppleServiceError.missingTranslation
    }
    session = TranslationSession(installedSource: try AppleLanguages.language(source), target: try AppleLanguages.language(target))
  }

  func translate(_ text: String) async throws -> String {
    try Task.checkCancellation()
    return try await session.translate(text).targetText
  }
}
