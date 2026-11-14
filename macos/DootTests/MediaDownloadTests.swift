import XCTest

@testable import Doot

final class MediaDownloadTests: XCTestCase {
  func testOnlyPublicLookingHTTPSFileLinksAreAccepted() {
    let good = ["https://example.com/talk.mp3", " https://cdn.example.org/a/b.mp4?x=1 \n", "HTTPS://Example.com/x"]
    for text in good { XCTAssertNotNil(MediaDownload.parse(text), text) }
    let bad = [
      "http://example.com/a.mp3", "ftp://example.com/a.mp3", "https://localhost/a.mp3", "https://localhost./a.mp3",
      "https://printer.local/a.mp3", "https://app.localhost/a.mp3", "https://192.168.1.5/a.mp3",
      "https://2130706433/a.mp3", "https://[::1]/a.mp3", "https://user:pass@example.com/a.mp3",
      "https://user@example.com/a.mp3", "https:///a.mp3", "not a url", "",
    ]
    for text in bad { XCTAssertNil(MediaDownload.parse(text), text) }
  }

  func testFileNameKeepsTheRemoteNameAndPicksTheExtension() {
    func name(_ url: String, _ mime: String? = nil) -> String {
      MediaDownload.fileName(for: URL(string: url)!, mimeType: mime)
    }
    XCTAssertEqual(name("https://example.com/a/talk.mp3", "video/mp4"), "talk.mp3")
    XCTAssertEqual(name("https://example.com/stream", "audio/mpeg"), "stream.mp3")
    XCTAssertEqual(name("https://example.com/stream", nil), "stream")
    XCTAssertEqual(name("https://example.com/", nil), "media")
    XCTAssertEqual(name("https://example.com/..", nil), "media")
  }

  func testSizeLimitAndResponseDecisions() {
    let limit = MediaDownload.maxBytes
    XCTAssertFalse(MediaDownload.exceedsLimit(written: limit, expected: limit))
    XCTAssertFalse(MediaDownload.exceedsLimit(written: 10, expected: -1))
    XCTAssertTrue(MediaDownload.exceedsLimit(written: limit + 1, expected: -1))
    XCTAssertTrue(MediaDownload.exceedsLimit(written: 0, expected: limit + 1))
    XCTAssertNil(MediaDownload.rejection(status: 200, mimeType: "audio/mpeg"))
    XCTAssertNil(MediaDownload.rejection(status: 200, mimeType: nil))
    XCTAssertEqual(MediaDownload.rejection(status: 404, mimeType: "text/html"), .notAFile)
    XCTAssertEqual(MediaDownload.rejection(status: 206, mimeType: "audio/mpeg"), .notAFile)
    XCTAssertEqual(MediaDownload.rejection(status: 200, mimeType: "text/html"), .webpage)
  }

  func testDelegateRefusesRedirectsAndOversizeTransfersWithoutTheNetwork() throws {
    let url = try XCTUnwrap(URL(string: "https://example.com/a.mp3"))
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    // These tasks are never resumed, so nothing is sent.
    let redirected = DownloadDelegate(url: url, progress: { _ in })
    var next: URLRequest? = URLRequest(url: url)
    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
    redirected.urlSession(session, task: session.downloadTask(with: url), willPerformHTTPRedirection: response,
      newRequest: URLRequest(url: url)) { next = $0 }
    XCTAssertNil(next)
    XCTAssertEqual(redirected.failure, .tooLargeOrRedirected)

    let reports = ReportCounter()
    let large = DownloadDelegate(url: url, progress: { _ in reports.add() })
    large.urlSession(session, downloadTask: session.downloadTask(with: url), didWriteData: 10,
      totalBytesWritten: 10, totalBytesExpectedToWrite: 100)
    XCTAssertNil(large.failure)
    XCTAssertEqual(reports.count, 1)
    large.urlSession(session, downloadTask: session.downloadTask(with: url), didWriteData: 1,
      totalBytesWritten: MediaDownload.maxBytes + 1, totalBytesExpectedToWrite: -1)
    XCTAssertEqual(large.failure, .tooLargeOrRedirected)
  }

  func testProgressTextShowsBytesAndPercentWhenTheLengthIsKnown() {
    XCTAssertTrue(DownloadProgress(name: "a.mp3", bytes: 50, total: 100).text.hasSuffix("50%"))
    XCTAssertFalse(DownloadProgress(name: "a.mp3", bytes: 50).text.contains("%"))
    XCTAssertNil(DownloadProgress(name: "a.mp3", bytes: 50).fraction)
  }
}

private final class ReportCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  var count: Int { lock.withLock { value } }
  func add() { lock.withLock { value += 1 } }
}

/// Fake downloads that drive `AppModel.beginURLImport` without a network.
@MainActor
final class AppModelURLImportTests: XCTestCase {
  private func suite() throws -> UserDefaults {
    let name = "doot-url-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    addTeardownBlock { defaults.removePersistentDomain(forName: name) }
    return defaults
  }

  private func until(_ condition: () -> Bool) async throws {
    let end = Date().addingTimeInterval(3)
    while !condition() {
      guard Date() < end else { throw SessionError.failed("URL import test timed out.") }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  func testBadLinkAndHistoryOffAreRefusedBeforeAnyDownload() throws {
    let model = AppModel(defaults: try suite(), importRunner: { _, _, _, _, _, _, _ in .noTranscript },
      offersImportExport: false, downloader: { _, _ in XCTFail("No network call is allowed."); throw CancellationError() })
    model.beginURLImport("http://example.com/a.mp3")
    XCTAssertEqual(model.snapshot.phase, .failed)
    XCTAssertEqual(model.snapshot.failure?.message, "Paste a direct HTTPS audio or video file URL.")
    model.updatePreferences { $0.saveHistory = false }
    model.beginURLImport("https://example.com/a.mp3")
    XCTAssertEqual(model.snapshot.failure?.recovery, .history)
    model.updatePreferences { $0.saveHistory = true }
    model.startDemo()
    model.beginURLImport("https://example.com/a.mp3")
    XCTAssertEqual(model.snapshot.phase, .demo)
    model.stopDemo()
  }

  func testCancelStopsTheDownloadAndReturnsToIdle() async throws {
    let started = ReportCounter()
    let model = AppModel(defaults: try suite(), importRunner: { _, _, _, _, _, _, _ in
      XCTFail("A cancelled download must not import.")
      return .noTranscript
    }, offersImportExport: false, downloader: { _, _ in
      started.add()
      try await Task.sleep(for: .seconds(30))
      throw CancellationError()
    })
    model.beginURLImport("https://example.com/a.mp3")
    XCTAssertEqual(model.snapshot.phase, .downloading)
    XCTAssertEqual(model.captureLabel, "Cancel Import")
    XCTAssertTrue(model.languagesLocked)
    model.beginURLImport("https://example.com/b.mp3")
    XCTAssertEqual(model.snapshot.phase, .downloading)
    model.stop()
    XCTAssertEqual(model.snapshot.phase, .idle)
    XCTAssertFalse(model.languagesLocked)
    XCTAssertNil(model.snapshot.download)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(model.snapshot.phase, .idle)
    XCTAssertEqual(started.count, 1)
  }

  func testDownloadedFileIsImportedUnderItsRemoteNameAndDeletedAfterwards() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let file = folder.appending(path: "talk.wav")
    let seen = NameProbe()
    let model = AppModel(defaults: try suite(), importRunner: { url, _, _, _, ready, _, _ in
      seen.set(url.lastPathComponent, existed: FileManager.default.fileExists(atPath: url.path))
      try ready()
      return .noTranscript
    }, offersImportExport: false, downloader: { _, _ in
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data([1]).write(to: file)
      return file
    })
    model.beginURLImport("https://example.com/dir/talk.wav")
    try await until { model.snapshot.phase == .idle && seen.name != nil }
    XCTAssertEqual(seen.name, "talk.wav")
    XCTAssertTrue(seen.existed)
    try await until { !FileManager.default.fileExists(atPath: folder.path) }
  }

  func testDownloadErrorShowsItsMessageAndUnlocks() async throws {
    let model = AppModel(defaults: try suite(), importRunner: { _, _, _, _, _, _, _ in .noTranscript },
      offersImportExport: false, downloader: { _, _ in throw MediaDownloadError.webpage })
    model.beginURLImport("https://example.com/page")
    try await until { model.snapshot.phase == .failed }
    XCTAssertEqual(model.snapshot.failure?.message, "This link opens a webpage, not an audio or video file.")
    XCTAssertFalse(model.languagesLocked)
  }
}

private final class NameProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: (String, Bool)?
  var name: String? { lock.withLock { stored?.0 } }
  var existed: Bool { lock.withLock { stored?.1 ?? false } }
  func set(_ name: String, existed: Bool) { lock.withLock { stored = (name, existed) } }
}
