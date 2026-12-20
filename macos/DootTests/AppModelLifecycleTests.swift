import AudioToolbox
import DootCore
import SwiftUI
import XCTest

@testable import Doot

/// Drives AppModel with a fake capture worker, so no audio, provider, or Keychain is touched.
@MainActor
final class AppModelLifecycleTests: XCTestCase {
  private func until(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(3)
    while !condition() {
      guard Date() < deadline else { return XCTFail("Timed out waiting for \(what).") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  /// Blocks the fake worker until the journal is cancelled, like the real loop.
  private nonisolated static func waitForCancel(_ journal: EventJournal) throws {
    while true {
      try journal.checkCancellation()
      Thread.sleep(forTimeInterval: 0.005)
    }
  }

  func testVisibleOverlayRecordsOneFrameForEachCaptionAndKeepsTimingsAfterStop() async throws {
    try XCTSkipIf(NSScreen.screens.isEmpty, "A visible display is required for the frame callback")
    let seen = JournalBox()
    let model = AppModel(runner: { _, journal, ready, _ in
      seen.journal = journal
      try ready()
      try Self.waitForCancel(journal)
    }, defaults: try throwawayDefaults())
    let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 720, height: 180),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: CaptionOverlayView(model: model))
    window.orderFront(nil)
    defer { window.close(); model.stop() }
    model.start()
    try await until("capture") { model.snapshot.phase == .capturing }
    let journal = try XCTUnwrap(seen.journal)
    let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
    journal.recordCapturedAudio([0.5], nanoseconds: now - 150_000_000, sampleRate: 16_000)
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "Hello"))
    try await until("first frame") { journal.timingDiagnostics.cold.onsetToFirstOverlay.count == 1 }
    journal.onEvent(event: .sourceFinal(segment: 1, text: "Hello."))
    journal.onEvent(event: .sourcePartial(segment: 2, committed: "", tentative: "Next"))
    try await until("second frame") { journal.timingDiagnostics.ongoing.eventToFirstOverlay.count == 1 }
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertEqual(model.timingDiagnostics.overall.eventToFirstOverlay.count, 2)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(model.timingDiagnostics.cold.onsetToFirstOverlay.p50Milliseconds), 150)
  }

  func testStopWhileStartingEndsIdleWithoutFailure() async throws {
    let model = AppModel { _, journal, _, _ in try Self.waitForCancel(journal) }
    model.start()
    XCTAssertEqual(model.snapshot.phase, .starting)
    model.stop()
    XCTAssertEqual(model.snapshot.phase, .stopping)
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.failure)
  }

  func testAppleStartNeedsNoAccountAndNeverCountsUsageOrPausesForTheLimit() async throws {
    let defaults = try throwawayDefaults(), engine = FakeEngine()
    engine.sent = 3_600
    let model = AppModel(appleRunner: { _, journal, ready, _ in
      journal.attach(engine.control)
      try ready()
      try Self.waitForCancel(journal)
    }, defaults: defaults)
    model.usagePollInterval = .milliseconds(10)
    model.updatePreferences { $0.speechRoute = .apple; $0.sessionLimitMinutes = 15 }
    XCTAssertEqual(model.account, .signedOut())
    model.toggleCapture()
    try await until("Apple capturing") { model.snapshot.phase == .capturing }
    try await Task.sleep(for: .milliseconds(40))
    XCTAssertTrue(model.onDevice)
    XCTAssertEqual(model.sessionSentSeconds, 0)
    XCTAssertEqual(model.snapshot.phase, .capturing)
    model.pause()
    XCTAssertTrue(engine.paused)
    model.resume()
    XCTAssertFalse(engine.paused)
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertEqual(model.sessionSentSeconds, 0)
  }

  func testMissingAppleAssetsOffersSettingsWithoutStartingCapture() async throws {
    let model = AppModel(appleRunner: { settings, _, _, _ in
      guard #available(macOS 26, *) else { throw SessionError.settings("Apple captions need macOS 26 or later.") }
      try AppleRoute.validate(settings, report: AppleLanguageReport(speech: .supported))
    }, defaults: try throwawayDefaults())
    model.updatePreferences { $0.speechRoute = .apple }
    model.toggleCapture()
    try await until("missing asset failure") { model.snapshot.phase == .failed }
    XCTAssertTrue(model.snapshot.failure?.message.contains("Download the Apple speech language") == true)
    XCTAssertNil(model.snapshot.failure?.recovery, "The existing nil recovery opens Settings.")
  }

  func testCueDoesNotClearAnUntranslatedLineOrProviderNotice() async throws {
    let seen = JournalBox()
    let model = AppModel(runner: { _, journal, ready, _ in
      seen.journal = journal
      try ready()
      try Self.waitForCancel(journal)
    }, defaults: try throwawayDefaults())
    model.start()
    try await until("capturing") { model.snapshot.phase == .capturing }
    let journal = try XCTUnwrap(seen.journal)
    for (id, warning) in ["The last line was not translated. It shows the original speech.", "Provider warning."].enumerated() {
      journal.captureStatus(warning)
      try await until("notice") { model.snapshot.notice == warning }
      journal.expectCue("[laughter]")
      journal.onEvent(event: .sourceFinal(segment: UInt64(id + 1), text: ""))
      journal.onEvent(event: .translation(segment: UInt64(id + 1), committed: "[laughter]", tentative: "", status: .final, revision: 1))
      try await until("cue") { model.snapshot.lines.last?.id == UInt64(id + 1) }
      XCTAssertEqual(model.snapshot.notice, warning)
    }
    journal.onEvent(event: .sourceFinal(segment: 3, text: "hello"))
    journal.onEvent(event: .translation(segment: 3, committed: "Hallo", tentative: "", status: .final, revision: 1))
    try await until("translated speech clears notice") { model.snapshot.notice == nil }
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
  }

  func testSecondStartWhileActiveIsIgnored() async throws {
    let calls = Counter()
    let model = AppModel { _, journal, _, _ in
      calls.increment()
      try Self.waitForCancel(journal)
    }
    model.start()
    model.start()
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertEqual(calls.value, 1)
  }

  func testPermissionFailureOffersPrivacySettings() async throws {
    let model = AppModel { _, _, _, _ in throw SessionError.audioAccess("Tap denied.") }
    model.start()
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure, CaptionFailure(message: "Tap denied.", recovery: .audioPermissions))
  }

  func testMicrophoneSourceOffersTheMicrophonePaneForSilenceAndDenial() async throws {
    let seen = JournalBox(), starts = Counter()
    let model = AppModel(runner: { _, journal, _, _ in
      starts.increment()
      guard starts.value == 1 else { throw SessionError.audioAccess("Mic denied.") }
      seen.journal = journal
      try Self.waitForCancel(journal)
    }, defaults: try throwawayDefaults())
    model.updatePreferences { $0.audioSource = .microphone }
    model.start()
    XCTAssertEqual(model.sessionSource, .microphone)
    try await until("journal") { seen.journal != nil }
    try XCTUnwrap(seen.journal).reportNoSignal(true)
    try await until("warning") { model.snapshot.audioWarning != nil }
    XCTAssertEqual(model.snapshot.audioWarning?.recovery, .microphonePermission)
    XCTAssertTrue(model.snapshot.audioWarning?.message.contains("microphone") == true)
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    model.start()
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure, CaptionFailure(message: "Mic denied.", recovery: .microphonePermission))
  }

  func testAppSourceThatIsNotPlayingFailsWithRetry() async throws {
    let model = AppModel(runner: { _, _, _, _ in throw AppAudio.NotPlaying(name: "Safari") }, defaults: try throwawayDefaults())
    model.updatePreferences { $0.audioSource = .app(bundleID: "com.apple.Safari", name: "Safari") }
    model.start()
    XCTAssertEqual(model.sessionSource, .app(bundleID: "com.apple.Safari", name: "Safari"))
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure,
      CaptionFailure(message: "No audio from Safari yet. Play something in Safari, then start again.", recovery: .retry))
  }

  func testOtherFailureOffersRetryAndRestartClearsIt() async throws {
    let model = AppModel { _, _, _, _ in throw SessionError.failed("No output device.") }
    model.start()
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure?.recovery, .retry)
    model.start()
    XCTAssertEqual(model.snapshot.phase, .starting)
    XCTAssertNil(model.snapshot.failure)
    try await until("second failure") { model.snapshot.phase == .failed }
  }

  func testErrorAfterUserStopIsLoggedNotShown() async throws {
    let model = AppModel { _, journal, _, _ in
      do { try Self.waitForCancel(journal) } catch { throw SessionError.failed("Teardown broke.") }
    }
    model.start()
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.failure)
    try await until("log line") { model.eventLog.contains { $0.contains("Teardown broke.") } }
  }

  func testNoSignalWarningDoesNotHideAFailureAndClears() async throws {
    let seen = JournalBox()
    let model = AppModel { _, journal, _, _ in
      seen.journal = journal
      try Self.waitForCancel(journal)
    }
    model.start()
    try await until("journal") { seen.journal != nil }
    let journal = try XCTUnwrap(seen.journal)
    journal.reportNoSignal(true)
    try await until("warning") { model.snapshot.audioWarning != nil }
    XCTAssertEqual(model.snapshot.audioWarning?.recovery, .audioPermissions)
    XCTAssertFalse(model.snapshot.audioWarning?.message.contains("denied") ?? true,
                   "Silence must not be reported as denied permission.")
    journal.onEvent(event: .error(message: "Provider rejected the key."))
    try await until("failure") { model.snapshot.failure != nil }
    XCTAssertEqual(model.snapshot.banner?.message, "Provider rejected the key.")
    journal.reportNoSignal(false)
    try await until("warning cleared") { model.snapshot.audioWarning == nil }
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
  }

  func testCaptionLagWindowResetsWhenANewCaptureStarts() async throws {
    let starts = Counter()
    let model = AppModel { _, journal, _, _ in
      starts.increment()
      if starts.value == 1 {
        let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
        journal.recordCapturedAudio([0.5], nanoseconds: now - 500_000_000, sampleRate: 48_000)
        journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
      }
      try Self.waitForCancel(journal)
    }
    model.start()
    try await until("a lag sample") { model.captionLag.count == 1 }
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    model.start()
    XCTAssertEqual(model.captionLag.count, 0)
    model.stop()
    try await until("second idle") { model.snapshot.phase == .idle }
  }

  func testLateNoteShowsWhenCaptionsRunLateAndClearsOnPause() async throws {
    let engine = FakeEngine()
    let model = AppModel(runner: { _, journal, onReady, _ in
      journal.attach(engine.control)
      try onReady()
      // Onsets 9, 7, and 5 s ago, each after 2 s of quiet: lags of about 9, 7, and 5 s.
      let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
      for (segment, ago) in [(UInt64(1), UInt64(9)), (2, 7), (3, 5)] {
        journal.recordCapturedAudio([0.5], nanoseconds: now - ago * 1_000_000_000, sampleRate: 48_000)
        journal.onEvent(event: .sourcePartial(segment: segment, committed: "", tentative: "late"))
      }
      try Self.waitForCancel(journal)
    }, defaults: try throwawayDefaults())
    XCTAssertNil(model.snapshot.lateSeconds)
    model.start()
    try await until("late note") { model.snapshot.lateSeconds != nil }
    XCTAssertEqual(model.snapshot.lateSeconds, 7, "The median of the newest samples, in whole seconds.")
    try await until("capturing") { model.snapshot.phase == .capturing }
    model.pause()
    XCTAssertNil(model.snapshot.lateSeconds, "Pause clears the note.")
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.lateSeconds)
  }

  /// A model whose fake worker lends `engine` to the journal and reports ready, like the real one.
  private func pausableModel(_ engine: FakeEngine, defaults: UserDefaults) -> AppModel {
    let model = AppModel(runner: { _, journal, onReady, _ in
      journal.attach(engine.control)
      try onReady()
      try Self.waitForCancel(journal)
    }, defaults: defaults)
    model.usagePollInterval = .milliseconds(10)
    return model
  }

  private func throwawayDefaults() throws -> UserDefaults {
    let name = "doot-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    addTeardownBlock { defaults.removePersistentDomain(forName: name) }
    return defaults
  }

  func testPauseResumeAndStopFromPaused() async throws {
    let engine = FakeEngine()
    let model = pausableModel(engine, defaults: try throwawayDefaults())
    model.pause()
    XCTAssertEqual(model.snapshot.phase, .idle, "Nothing runs, so there is nothing to pause.")
    XCTAssertNil(model.pauseLabel)
    model.start()
    XCTAssertNil(model.pauseLabel, "Starting is not capturing yet.")
    try await until("capturing") { model.snapshot.phase == .capturing }
    XCTAssertEqual(model.pauseLabel, "Pause Captions")
    model.togglePause()
    XCTAssertEqual(model.snapshot.phase, .paused)
    XCTAssertTrue(engine.paused)
    XCTAssertEqual(model.pauseLabel, "Resume Captions")
    XCTAssertEqual(model.captureLabel, "Stop Capturing")
    XCTAssertTrue(model.languagesLocked, "Settings stay locked while paused.")
    model.togglePause()
    XCTAssertEqual(model.snapshot.phase, .capturing)
    XCTAssertFalse(engine.paused)
    model.pause()
    model.stop()
    XCTAssertEqual(model.snapshot.phase, .stopping)
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.failure)
  }

  func testSampleCaptionsCannotBePaused() {
    let model = AppModel(runner: { _, _, _, _ in })
    model.demoTimeScale = 0.01
    model.startDemo()
    XCTAssertEqual(model.snapshot.phase, .demo)
    model.pause()
    XCTAssertEqual(model.snapshot.phase, .demo)
    XCTAssertNil(model.pauseLabel)
    model.stopDemo()
  }

  func testSessionLimitPausesAndResumeAllowsAnotherFullInterval() async throws {
    let defaults = try throwawayDefaults()
    let engine = FakeEngine()
    let model = pausableModel(engine, defaults: defaults)
    model.updatePreferences { $0.sessionLimitMinutes = 15 }
    model.start()
    try await until("capturing") { model.snapshot.phase == .capturing }
    engine.sent = 14 * 60
    try await until("usage read") { model.sessionSentSeconds == 14 * 60 }
    XCTAssertEqual(model.snapshot.phase, .capturing, "Under the limit, capture continues.")
    engine.sent = 15 * 60
    try await until("limit pause") { model.snapshot.phase == .paused }
    XCTAssertTrue(engine.paused, "The limit pauses the engine, not only the screen.")
    XCTAssertEqual(model.snapshot.pauseReason, "Session limit reached (15 min). Resume to continue.")
    model.resume()
    XCTAssertNil(model.snapshot.pauseReason)
    engine.sent = 29 * 60
    try await until("usage read") { model.sessionSentSeconds == 29 * 60 }
    XCTAssertEqual(model.snapshot.phase, .capturing, "Resume grants a full new interval.")
    engine.sent = 30 * 60
    try await until("second limit pause") { model.snapshot.phase == .paused }
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
  }

  func testNoLimitWhenOffAndTheLastSecondsCountAfterStop() async throws {
    let engine = FakeEngine()
    let model = pausableModel(engine, defaults: try throwawayDefaults())
    model.start()
    try await until("capturing") { model.snapshot.phase == .capturing }
    engine.sent = 500 * 60
    try await until("usage read") { model.sessionSentSeconds == 500 * 60 }
    XCTAssertEqual(model.snapshot.phase, .capturing, "Off means no limit.")
    model.usagePollInterval = .seconds(60)
    engine.sent = 500 * 60 + 7
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
    XCTAssertEqual(model.sessionSentSeconds, 500 * 60 + 7, "The final read happens after the engine stops.")
  }

  func testEngineRejectionIsShownAsPlainTextAndOffersSettings() async throws {
    let model = AppModel(runner: { _, _, _, _ in
      throw EngineError.InvalidSettings(message: "model name is too long")
    })
    model.start()
    try await until("failure") { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure, CaptionFailure(message: "model name is too long", recovery: nil))
  }

  /// A model signed in with a fake server, so no Keychain or network is used.
  private func signedInModel(_ seen: SettingsBox) throws -> AppModel {
    let server = FakeAccountServer()
    server.token = "doot_session"
    let model = AppModel(runner: { settings, _, _, _ in seen.value = settings }, defaults: try throwawayDefaults(),
      accounts: server.services())
    model.restoreAccount()
    return model
  }

  func testCloudStartSendsTheTokenToTheDootServerWithFixedModels() async throws {
    let seen = SettingsBox()
    let model = try signedInModel(seen)
    model.updatePreferences {
      $0.translateEnabled = true
      $0.sourceLanguage = "es"
      $0.targetLanguage = "en"
      $0.glossaryText = "Kylian Mbappé\nVinícius Júnior, Jude Bellingham"
    }
    model.toggleCapture()
    try await until("settings") { seen.value != nil }
    XCTAssertEqual(seen.value?.relayUrl, "http://localhost:8787")
    XCTAssertEqual(seen.value?.apiKey, "doot_session")
    XCTAssertEqual(seen.value?.contextKey, "doot_session", "Name learning is on by default and uses the same token.")
    XCTAssertNil(seen.value?.model, "The server allows fixed models only.")
    XCTAssertEqual(seen.value?.nameSearch, false)
    XCTAssertEqual(seen.value?.silenceGate, true, "The gate is on by default.")
    XCTAssertEqual(seen.value?.glossary, ["Kylian Mbappé", "Vinícius Júnior", " Jude Bellingham"])
  }

  func testEveryCloudRouteUsesTheTokenAndNameLearningCanBeOff() async throws {
    for (route, service, learn) in [(SpeechRoute.sarvam, SpeechService.sarvam, true), (.openai, .openAi, false)] {
      let seen = SettingsBox()
      let model = try signedInModel(seen)
      model.updatePreferences { $0.speechRoute = route; $0.learnNames = learn }
      model.toggleCapture()
      try await until("settings") { seen.value != nil }
      XCTAssertEqual(seen.value?.service, service)
      XCTAssertEqual(seen.value?.apiKey, "doot_session")
      XCTAssertEqual(seen.value?.contextKey, learn ? "doot_session" : nil)
    }
  }

  func testCloudStartWhileSignedOutDoesNotStartAndAsksForSignIn() async throws {
    let calls = Counter()
    let model = AppModel(runner: { _, _, _, _ in calls.increment() }, defaults: try throwawayDefaults(),
      accounts: FakeAccountServer().services())
    model.toggleCapture()
    XCTAssertEqual(model.snapshot.phase, .failed)
    XCTAssertEqual(model.snapshot.failure, CaptionFailure(message: "Sign in to Doot to use cloud captions.", recovery: nil))
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(calls.value, 0)
  }

  func testStillStoppingNoticeNamesTheWait() async throws {
    let release = DispatchSemaphore(value: 0)
    let model = AppModel { _, _, _, _ in release.wait() }
    model.stopNoticeDelay = .milliseconds(30)
    model.start()
    model.stop()
    try await until("notice") { model.snapshot.notice?.contains("Still stopping") == true }
    release.signal()
    try await until("idle") { model.snapshot.phase == .idle }
  }

  func testQuitDoesNotWaitForeverOnAHungWorker() async throws {
    let release = DispatchSemaphore(value: 0)
    let model = AppModel { _, _, _, _ in release.wait() }
    model.start()
    let began = Date()
    await model.shutdown(timeout: .milliseconds(150))
    XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    XCTAssertTrue(model.quitting)
    release.signal()
    try await until("idle") { model.snapshot.phase == .idle }
  }
}

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.lock(); count += 1; lock.unlock() }
  var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class JournalBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: EventJournal?
  var journal: EventJournal? {
    get { lock.lock(); defer { lock.unlock() }; return stored }
    set { lock.lock(); stored = newValue; lock.unlock() }
  }
}

/// A stand-in for the Rust engine: records pause calls and reports the sent audio that a test sets.
private final class FakeEngine: @unchecked Sendable {
  private let lock = NSLock()
  private var sentValue = 0.0
  private var pausedValue = false
  var sent: Double {
    get { lock.lock(); defer { lock.unlock() }; return sentValue }
    set { lock.lock(); sentValue = newValue; lock.unlock() }
  }
  var paused: Bool { lock.lock(); defer { lock.unlock() }; return pausedValue }
  var control: EngineControl {
    EngineControl(
      setPaused: { [self] value in lock.lock(); pausedValue = value; lock.unlock() },
      sentSeconds: { [self] in sent })
  }
}

private final class SettingsBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: EngineSettings?
  var value: EngineSettings? {
    get { lock.lock(); defer { lock.unlock() }; return stored }
    set { lock.lock(); stored = newValue; lock.unlock() }
  }
}
