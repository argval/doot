import AVFoundation
import Speech
import XCTest

@testable import Doot

final class AppleSpeechTests: XCTestCase {
  func testLanguageMappingPreservesRegionAndScriptAndRejectsAuto() throws {
    guard #available(macOS 26, *) else { throw XCTSkip("Apple speech requires macOS 26 or later.") }
    let english = try AppleLanguages.language(" en_US ")
    XCTAssertEqual(english.languageCode?.identifier, "en")
    XCTAssertEqual(english.region?.identifier, "US")
    let chinese = try AppleLanguages.language("zh-Hant-TW")
    XCTAssertEqual(chinese.script?.identifier, "Hant")
    XCTAssertEqual(chinese.region?.identifier, "TW")
    XCTAssertEqual(try AppleLanguages.language("hi").languageCode?.identifier, "hi")
    for invalid in ["auto", " AUTO ", "", "en--US", "https://en", "e"] {
      XCTAssertThrowsError(try AppleLanguages.language(invalid))
    }
  }

  func testAudioTimesRoundToMillisecondsAndRejectNonNumericPositions() throws {
    guard #available(macOS 26, *) else { throw XCTSkip("Apple speech requires macOS 26 or later.") }
    XCTAssertEqual(AppleSpeechTime.milliseconds(CMTime(value: 48_000, timescale: 48_000)), 1_000)
    XCTAssertEqual(AppleSpeechTime.milliseconds(CMTime(value: 1_501, timescale: 1_000_000)), 2)
    XCTAssertEqual(AppleSpeechTime.milliseconds(CMTime(value: -1, timescale: 1)), 0)
    XCTAssertEqual(AppleSpeechTime.milliseconds(.invalid), 0)
    XCTAssertEqual(AppleSpeechTime.milliseconds(.indefinite), 0)
  }

  func testEnglishSpeechRecognizesFixtureWithInstalledAssets() async throws {
    guard #available(macOS 26, *) else { throw XCTSkip("Apple speech requires macOS 26 or later.") }
    let installed = await SpeechTranscriber.installedLocales.map(\.identifier).sorted()
    print("Installed Apple speech locales: \(installed.joined(separator: ", "))")
    for target in ["es", "hi"] {
      let status = try await AppleLanguages.translation(source: "en", target: target)
      print("Apple translation en → \(target): \(status)")
    }
    let status = try await AppleLanguages.speech("en")
    guard status == .installed else {
      throw XCTSkip("English speech module assets are not ready: AssetInventory reports \(status). Installed locales: \(installed). This test never downloads assets.")
    }
    let collected = SpeechTestOutput()
    let session = try await AppleSpeechSession(language: "en", sampleRate: 16_000,
      onEvent: { collected.add($0) }, onError: { collected.fail($0) })
    do {
      let reader = try await MediaFileReader(url: AppleTestMedia.englishURL)
      for try await chunk in reader { try await session.feed(chunk.samples) }
      try await session.finish()
    } catch {
      await session.cancel()
      throw error
    }
    let finals = collected.finals
    XCTAssertTrue(finals.contains { text in
      let text = text.lowercased()
      return text.contains("computers") || text.contains("speech")
    }, "Expected computers or speech in final text: \(finals)")
    XCTAssertTrue(collected.errors.isEmpty, collected.errors.joined(separator: "; "))
    XCTAssertEqual(session.droppedFrames, 0, "File input must wait instead of dropping audio.")
  }
}

@available(macOS 26, *)
private final class SpeechTestOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  private var failures: [String] = []
  var finals: [String] { lock.withLock { stored } }
  var errors: [String] { lock.withLock { failures } }
  func add(_ event: AppleSpeechEvent) {
    if case .speechFinal(let text, _, _) = event { lock.withLock { stored.append(text) } }
  }
  func fail(_ error: any Error) { lock.withLock { failures.append(error.localizedDescription) } }
}
