import Darwin
import DootCore
import Foundation
import XCTest

@testable import Doot

/// Opt-in 30-minute test of the real capture worker, bridge, ASR, and configured translation.
final class LongRunTests: XCTestCase {
  func testThirtyMinutesOfSystemAudio() throws {
    executionTimeAllowance = 2_100
    let environment = try Self.developmentEnvironment()
    let key = environment["DEEPGRAM_API_KEY"] ?? ""
    let options = CaptionPreferences.load()
    let llmKey = environment["LLM_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }
      ?? environment["OPENAI_API_KEY"] ?? ""
    guard !key.isEmpty, !llmKey.isEmpty else {
      XCTFail("Set DEEPGRAM_API_KEY and LLM_API_KEY or OPENAI_API_KEY in the repo-root .env.")
      return
    }
    let settings = EngineSettings(
      srcLang: "en", dstLang: options.targetLanguage,
      asrApiKey: key, asrModel: environment["ASR_MODEL"] ?? options.asrModel,
      llmApiKey: llmKey, llmBaseUrl: environment["LLM_BASE_URL"] ?? options.llmBaseURL,
      llmTentativeModel: environment["LLM_TENTATIVE_MODEL"] ?? "gpt-6-luna",
      llmFinalModel: environment["LLM_FINAL_MODEL"] ?? "gpt-6-luna",
      llmReasoningEffort: environment["LLM_REASONING_EFFORT"] ?? "low",
      translatePartials: options.translatePartials, glossary: options.glossary,
      maxSegmentMs: options.maxSegmentMs)
    let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "en", withExtension: "wav"))
    let monitor = SoakMonitor()
    let journal = EventJournal(receiveEvent: { monitor.accept($0) }) { _ in }
    let player = RepeatingPlayback(clip: clip, journal: journal, monitor: monitor)
    defer {
      player.stop()
      let attachment = XCTAttachment(string: player.resourceReport)
      attachment.name = "30-minute CPU and RSS samples"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    let timeout = DispatchWorkItem { journal.cancel() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 1_860, execute: timeout)
    defer { timeout.cancel() }
    do {
      try LiveSession.run(settings: settings, journal: journal, onReady: {
        player.start()
      }) { print($0) }
    } catch SessionError.cancelled {
      // The playback deadline ends the session. Assertions below check health and duration.
    }
    try journal.verify()
    monitor.verify()
    XCTAssertNotNil(journal.firstSourceDelayMilliseconds)
  }

  /// Sources the same trusted development file as the existing live-test scripts. Credentials
  /// stay in a private pipe, outside Xcode's launch environment, arguments, and result logs.
  private static func developmentEnvironment() throws -> [String: String] {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let command = Process()
    let output = Pipe()
    command.executableURL = URL(fileURLWithPath: "/bin/sh")
    command.arguments = ["-c", "set -a; . \"$1\" >/dev/null 2>&1 || exit 1; exec /usr/bin/env -0",
                         "doot-soak", root.appendingPathComponent(".env").path]
    command.standardOutput = output
    command.standardError = FileHandle.nullDevice
    try command.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    command.waitUntilExit()
    guard command.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
      throw SessionError.failed("Cannot load the repo-root .env for the development soak test.")
    }
    var values: [String: String] = [:]
    for entry in text.split(separator: "\0") {
      let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
    }
    return values
  }
}

/// Shares bounded counters between provider callbacks and the playback worker.
private final class SoakMonitor: @unchecked Sendable {
  private let lock = NSLock()
  private var partials = 0
  private var finals = 0
  private var translations = 0
  private var lastPartial = ProcessInfo.processInfo.systemUptime
  private var lastFinal = ProcessInfo.processInfo.systemUptime
  private var lastTranslation = ProcessInfo.processInfo.systemUptime
  private var partialGap: TimeInterval = 0
  private var finalGap: TimeInterval = 0
  private var translationGap: TimeInterval = 0
  private var providerError: String?
  private var elapsed: TimeInterval = 0
  private var playbackFailed = false

  func accept(_ event: CaptionEvent) {
    lock.lock()
    defer { lock.unlock() }
    let now = ProcessInfo.processInfo.systemUptime
    switch event {
    case .sourcePartial(_, let text) where !text.isEmpty:
      partials += 1
      partialGap = max(partialGap, now - lastPartial)
      lastPartial = now
    case .sourceFinal(_, let text) where !text.isEmpty:
      finals += 1
      finalGap = max(finalGap, now - lastFinal)
      lastFinal = now
    case .translation(_, let text, _, .final, _) where !text.isEmpty:
      translations += 1
      translationGap = max(translationGap, now - lastTranslation)
      lastTranslation = now
    case .error(let message):
      providerError = message
      print("SOAK provider error: \(message)")
    default: break
    }
  }

  var healthFailure: String? {
    lock.lock()
    defer { lock.unlock() }
    if let providerError { return providerError }
    let now = ProcessInfo.processInfo.systemUptime
    if now - lastPartial >= 45 { return "Source partials stalled for 45 seconds." }
    if now - lastFinal >= 45 { return "Source finals stalled for 45 seconds." }
    if now - lastTranslation >= 60 { return "Final translations stalled for 60 seconds." }
    return nil
  }

  func finish(elapsed: TimeInterval, playbackFailed: Bool) {
    lock.lock()
    defer { lock.unlock() }
    self.elapsed = elapsed
    self.playbackFailed = playbackFailed
  }

  func verify() {
    lock.lock()
    defer { lock.unlock() }
    XCTAssertGreaterThanOrEqual(elapsed, 1_800, "The live session ended before 30 minutes.")
    XCTAssertFalse(playbackFailed, "The external speech player failed.")
    XCTAssertGreaterThan(partials, 0)
    XCTAssertGreaterThan(finals, 0)
    XCTAssertGreaterThan(translations, 0)
    let now = ProcessInfo.processInfo.systemUptime
    XCTAssertLessThan(max(partialGap, now - lastPartial), 45, "Source partials stalled.")
    XCTAssertLessThan(max(finalGap, now - lastFinal), 45, "Source finals stalled.")
    XCTAssertLessThan(max(translationGap, now - lastTranslation), 60, "Final translations stalled.")
    print("SOAK complete: \(partials) partials, \(finals) source finals, \(translations) final translations.")
  }
}

/// Repeats an external player and samples this test host, including its Rust worker threads.
private final class RepeatingPlayback: @unchecked Sendable {
  private let lock = NSLock()
  private var stopped = false
  private var process: Process?
  private var resourceLines: [String] = []
  private let clip: URL
  private let journal: EventJournal
  private let monitor: SoakMonitor

  init(clip: URL, journal: EventJournal, monitor: SoakMonitor) {
    self.clip = clip
    self.journal = journal
    self.monitor = monitor
  }

  func stop() {
    lock.lock()
    defer { lock.unlock() }
    stopped = true
    if let process, process.isRunning { process.terminate() }
  }

  var resourceReport: String {
    lock.lock()
    defer { lock.unlock() }
    return resourceLines.joined(separator: "\n")
  }

  func start() {
    DispatchQueue.global(qos: .utility).async { [self] in
      let start = ProcessInfo.processInfo.systemUptime
      var usage = rusage()
      let usageValid = getrusage(RUSAGE_SELF, &usage) == 0
      let initialCPU = Self.cpuSeconds(usage)
      var peakRSS = 0
      var nextSample = 0.0
      var failed = false
      defer {
        monitor.finish(elapsed: ProcessInfo.processInfo.systemUptime - start, playbackFailed: failed)
        journal.cancel()
      }
      while ProcessInfo.processInfo.systemUptime - start < 1_800 {
        lock.lock()
        if stopped { lock.unlock(); return }
        let playback = Process()
        playback.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        playback.arguments = [clip.path]
        process = playback
        do { try playback.run() }
        catch { failed = true; lock.unlock(); return }
        lock.unlock()
        while playback.isRunning {
          if let failure = monitor.healthFailure {
            print("SOAK failed: \(failure)")
            failed = true
            stop()
            return
          }
          let elapsed = ProcessInfo.processInfo.systemUptime - start
          if elapsed >= nextSample {
            let ps = Process()
            let output = Pipe()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "rss=", "-p", String(getpid())]
            ps.standardOutput = output
            do {
              try ps.run()
              let data = output.fileHandleForReading.readDataToEndOfFile()
              ps.waitUntilExit()
              guard ps.terminationStatus == 0,
                let text = String(data: data, encoding: .utf8),
                let rss = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                usageValid, getrusage(RUSAGE_SELF, &usage) == 0 else {
                failed = true; stop(); return
              }
              peakRSS = max(peakRSS, rss)
              let cpu = 100 * (Self.cpuSeconds(usage) - initialCPU) / max(elapsed, 0.001)
              let line = String(format: "SOAK %.0fs: RSS %.1f MiB, sampled peak %.1f MiB, average CPU %.1f%% of one core",
                                elapsed, Double(rss) / 1_024, Double(peakRSS) / 1_024, cpu)
              lock.lock()
              resourceLines.append(line)
              lock.unlock()
              print(line)
            } catch { failed = true; stop(); return }
            nextSample = elapsed + 30
          }
          if elapsed >= 1_800 { stop(); return }
          Thread.sleep(forTimeInterval: 0.25)
        }
        lock.lock()
        let wasStopped = stopped
        lock.unlock()
        if wasStopped { return }
        if playback.terminationStatus != 0 { failed = true; return }
        Thread.sleep(forTimeInterval: 2)
      }
    }
  }

  private static func cpuSeconds(_ usage: rusage) -> Double {
    Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
  }
}
