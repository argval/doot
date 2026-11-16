import DootCore
import XCTest

@testable import Doot

@MainActor
final class AppModelImportTests: XCTestCase {
  private func suite() throws -> UserDefaults {
    let name = "doot-import-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    addTeardownBlock { defaults.removePersistentDomain(forName: name) }
    return defaults
  }

  private func until(_ condition: () -> Bool) async throws {
    let end = Date().addingTimeInterval(3)
    while !condition() {
      guard Date() < end else { throw SessionError.failed("Import test timed out.") }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private nonisolated static func wait(_ journal: EventJournal) throws {
    while true { try journal.checkCancellation(); Thread.sleep(forTimeInterval: 0.005) }
  }

  func testImportLocksSettingsExcludesCaptureAndPreviewAndCancelsFromPause() async throws {
    let control = ImportControlProbe()
    let model = AppModel(runner: { _, _, _, _ in XCTFail("Capture must not start during import.") },
      defaults: try suite(), importRunner: { _, settings, _, journal, ready, progress, _ in
        XCTAssertNotNil(settings.historyDir)
        journal.attach(control.engineControl)
        try ready()
        progress(ImportProgress(name: "talk.wav", position: 2, duration: 10))
        try Self.wait(journal)
        return .noTranscript
      }, offersImportExport: false)
    model.usagePollInterval = .milliseconds(5)
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    XCTAssertEqual(model.snapshot.phase, .preparingImport)
    XCTAssertTrue(model.languagesLocked)
    model.start()
    model.startDemo()
    model.beginMediaImport(URL(fileURLWithPath: "/other.wav"))
    XCTAssertEqual(model.snapshot.phase, .preparingImport)
    try await until { model.snapshot.phase == .importing && model.snapshot.fileImport?.position == 2 }
    XCTAssertEqual(model.captureLabel, "Cancel Import")
    model.pause()
    XCTAssertEqual(model.snapshot.phase, .importPaused)
    XCTAssertTrue(control.paused)
    model.resume()
    XCTAssertEqual(model.snapshot.phase, .importing)
    XCTAssertFalse(control.paused)
    model.pause()
    model.stop()
    XCTAssertEqual(model.snapshot.phase, .stopping)
    try await until { model.snapshot.phase == .idle }
    XCTAssertNil(model.snapshot.fileImport)
    XCTAssertFalse(model.languagesLocked)
    XCTAssertTrue(model.snapshot.notice?.contains("stay in History") == true)
  }

  func testFinishNoSpeechAndFailureReturnToAnUnlockedPhase() async throws {
    let success = AppModel(defaults: try suite(), importRunner: { _, _, _, _, ready, _, finishing in
      try ready()
      finishing()
      return .noTranscript
    }, offersImportExport: false)
    success.beginMediaImport(URL(fileURLWithPath: "/quiet.wav"))
    try await until { success.snapshot.phase == .idle }
    XCTAssertEqual(success.snapshot.notice, "No transcript was produced. No speech may have been found.")
    XCTAssertNil(success.snapshot.fileImport)
    XCTAssertEqual(success.historyRevision, 1)
    let failure = AppModel(defaults: try suite(), importRunner: { _, _, _, _, _, _, _ in
      throw MediaFileError.noAudioTrack
    }, offersImportExport: false)
    failure.beginMediaImport(URL(fileURLWithPath: "/silent.mov"))
    try await until { failure.snapshot.phase == .failed }
    XCTAssertEqual(failure.snapshot.failure?.message, MediaFileError.noAudioTrack.localizedDescription)
    XCTAssertFalse(failure.languagesLocked)
  }

  func testHistoryOffAndRemoteURLAreRejectedBeforeTheWorkerRuns() throws {
    let model = AppModel(defaults: try suite(), importRunner: { _, _, _, _, _, _, _ in
      XCTFail("An invalid import must not reach the worker.")
      return .noTranscript
    }, offersImportExport: false)
    model.updatePreferences { $0.saveHistory = false }
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    XCTAssertEqual(model.snapshot.phase, .failed)
    XCTAssertEqual(model.snapshot.failure?.recovery, .history)
    XCTAssertTrue(model.snapshot.failure?.message.contains("Save new caption sessions") == true)
    model.updatePreferences { $0.saveHistory = true }
    model.beginMediaImport(URL(string: "https://example.com/talk.wav")!)
    XCTAssertEqual(model.snapshot.failure?.message, MediaFileError.localFilesOnly.localizedDescription)
    XCTAssertFalse(model.languagesLocked)
    XCTAssertFalse(model.importDroppedFiles([]))
    model.toggleClickThrough()
    XCTAssertFalse(model.importDroppedFiles([URL(fileURLWithPath: "/talk.wav")]))
  }

  func testFinishingStaysLockedUntilTheSessionIsResolved() async throws {
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let model = AppModel(defaults: try suite(), importRunner: { _, _, _, _, ready, _, finishing in
      try ready()
      finishing()
      release.wait()
      return .session(HistorySummary(id: "import-session", title: "", srcLang: "en", dstLang: nil,
        startedAtMs: 100, segmentCount: 1, preview: "hello"))
    }, offersImportExport: false)
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    try await until { model.snapshot.phase == .finishingImport }
    model.start()
    model.startDemo()
    model.pause()
    XCTAssertEqual(model.snapshot.phase, .finishingImport)
    XCTAssertTrue(model.languagesLocked)
    XCTAssertNil(model.pauseLabel)
    release.signal()
    try await until { model.snapshot.phase == .idle }
    XCTAssertFalse(model.languagesLocked)
    XCTAssertEqual(model.snapshot.notice, "Import finished. Captions are saved in History.")
  }

  func testCaptureAndPreviewRefuseImportWithoutChangingTheirPhase() async throws {
    let model = AppModel(runner: { _, journal, ready, _ in
      try ready()
      try Self.wait(journal)
    }, defaults: try suite(), importRunner: { _, _, _, _, _, _, _ in
      XCTFail("Import must not run beside capture or preview.")
      return .noTranscript
    }, offersImportExport: false)
    model.startDemo()
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    XCTAssertEqual(model.snapshot.phase, .demo)
    model.stopDemo()
    model.start()
    try await until { model.snapshot.phase == .capturing }
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    XCTAssertEqual(model.snapshot.phase, .capturing)
    model.stop()
    try await until { model.snapshot.phase == .idle }
  }

  func testImportSessionLimitPausesAndResumeAllowsMore() async throws {
    let control = ImportControlProbe()
    let model = AppModel(defaults: try suite(), importRunner: { _, _, _, journal, ready, _, _ in
      journal.attach(control.engineControl)
      try ready()
      try Self.wait(journal)
      return .noTranscript
    }, offersImportExport: false)
    model.usagePollInterval = .milliseconds(5)
    model.updatePreferences { $0.sessionLimitMinutes = 15 }
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    try await until { model.snapshot.phase == .importing }
    control.sent = 900
    try await until { model.snapshot.phase == .importPaused }
    XCTAssertEqual(model.sessionSentSeconds, 900)
    XCTAssertTrue(control.paused)
    model.resume()
    control.sent = 901
    try await until { model.sessionSentSeconds == 901 }
    XCTAssertEqual(model.snapshot.phase, .importing)
    model.stop()
    try await until { model.snapshot.phase == .idle }
    XCTAssertEqual(model.sessionSentSeconds, 901)
  }

  func testCancelDuringPreparationAndAppleImportNeverCountsUsage() async throws {
    let control = ImportControlProbe()
    control.sent = 900
    let model = AppModel(defaults: try suite(), importRunner: { _, _, route, journal, _, _, _ in
      XCTAssertEqual(route, .apple)
      journal.attach(control.engineControl)
      try Self.wait(journal)
      return .noTranscript
    }, offersImportExport: false)
    model.updatePreferences { $0.speechRoute = .apple }
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    model.stop()
    try await until { model.snapshot.phase == .idle }
    XCTAssertEqual(model.sessionSentSeconds, 0)
  }

  func testAppleImportSendsNoTokenAndNoServerEvenWhenSignedIn() async throws {
    let server = FakeAccountServer()
    server.token = "doot_t"
    let seen = ImportSettingsBox()
    let model = AppModel(defaults: try suite(), importRunner: { _, settings, _, _, _, _, _ in
      seen.value = settings
      return .noTranscript
    }, offersImportExport: false, accounts: server.services())
    model.restoreAccount()
    model.updatePreferences { $0.speechRoute = .apple }
    model.beginMediaImport(URL(fileURLWithPath: "/talk.wav"))
    try await until { seen.value != nil }
    XCTAssertEqual(seen.value?.apiKey, "")
    XCTAssertNil(seen.value?.contextKey)
    XCTAssertNil(seen.value?.relayUrl)
    try await until { model.snapshot.phase == .idle }
  }
}

private final class ImportSettingsBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: EngineSettings?
  var value: EngineSettings? {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

private final class ImportControlProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0.0
  private var pausedValue = false
  var sent: Double {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
  var paused: Bool { lock.withLock { pausedValue } }
  var engineControl: EngineControl {
    EngineControl(setPaused: { value in self.lock.withLock { self.pausedValue = value } },
      sentSeconds: { self.sent })
  }
}
