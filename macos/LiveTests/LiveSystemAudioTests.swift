import DootCore
import Foundation
import XCTest

@testable import Doot

/// Opt-in integration check. Captures an external player's output and calls real Deepgram.
final class LiveSystemAudioTests: XCTestCase {
  func testExternalPlaybackProducesSourceText() throws {
    let key = try Keychain.read("deepgram")
    guard !key.isEmpty else {
      XCTFail("Save a Deepgram key in Doot's window, then run scripts/test-live-capture.sh again.")
      return
    }
    let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "en", withExtension: "wav"))
    let playback = Process()
    playback.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    playback.arguments = [clip.path]
    defer { if playback.isRunning { playback.terminate() } }
    let journal = EventJournal { print($0) }
    playback.terminationHandler = { _ in
      let deadline = Date().addingTimeInterval(10)
      while Date() < deadline && !journal.isComplete(translating: false) {
        Thread.sleep(forTimeInterval: 0.05)
      }
      journal.cancel()
    }
    let settings = EngineSettings(
      srcLang: "en", dstLang: nil, asrApiKey: key, asrModel: "nova-3",
      llmApiKey: "", llmBaseUrl: "", llmTentativeModel: "", llmFinalModel: "",
      llmReasoningEffort: nil, translatePartials: false, glossary: "", maxSegmentMs: 8_000)
    // Bound the check even if permission is denied or playback fails.
    let timeout = DispatchWorkItem { journal.cancel() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timeout)
    defer { timeout.cancel() }
    do {
      try LiveSession.run(settings: settings, journal: journal, onReady: { try playback.run() }) {
        print($0)
      }
    } catch SessionError.cancelled {
      // Cancellation ends this bounded live check; the assertions below decide its result.
    }
    try journal.verify()
    let delay = try XCTUnwrap(
      journal.firstSourceDelayMilliseconds,
      "No source partial arrived. Allow Doot's system audio access, play speech, and retry.")
    let result = String(format: "PASS: real system capture → Deepgram → Swift. First source delay %.0f ms.", delay)
    print(result)
    let attachment = XCTAttachment(string: result)
    attachment.name = "Live capture delay"
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
