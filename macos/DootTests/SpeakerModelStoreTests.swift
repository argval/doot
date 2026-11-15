import CryptoKit
import XCTest

@testable import Doot

/// The speaker model install, with a local folder in place of the model repository.
final class SpeakerModelStoreTests: XCTestCase {
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appending(path: "doot-speaker-\(UUID())", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder.appending(path: "repo/sub"), withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: folder)
  }

  /// Two small files in the fake repository. `damage` gives the second one a wrong checksum.
  private func store(damage: Bool = false) throws -> SpeakerModelStore {
    var files: [SpeakerModelFile] = []
    for (remote, local, text) in [("a.bin", "a.bin", "first"), ("sub/b.bin", "model/b.bin", String(repeating: "x", count: 3_000_000))] {
      let data = Data(text.utf8)
      try data.write(to: folder.appending(path: "repo/\(remote)"))
      let digest = SHA256.hash(data: damage && local == "model/b.bin" ? Data("other".utf8) : data)
      files.append(SpeakerModelFile(remote: remote, local: local, bytes: Int64(data.count),
        sha256: digest.map { String(format: "%02x", $0) }.joined()))
    }
    var store = SpeakerModelStore(root: folder.appending(path: "SpeakerModel"), base: folder.appending(path: "repo"),
      version: "v1", files: files)
    store.prepare = { _ in }
    return store
  }

  private func leftovers(_ store: SpeakerModelStore) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: store.root.path)) ?? []
  }

  func testInstallChecksEveryFileAndRemoveDeletesIt() async throws {
    let store = try store()
    XCTAssertNil(store.installed)
    try FileManager.default.createDirectory(at: store.root.appending(path: "older-model/x"), withIntermediateDirectories: true)
    let reports = Reports()
    try await store.install { reports.add($0) }
    let installed = try XCTUnwrap(store.installed)
    XCTAssertEqual(try String(contentsOf: installed.appending(path: "a.bin"), encoding: .utf8), "first")
    XCTAssertEqual(leftovers(store), ["v1"], "no hidden download folder or older model stays behind")
    XCTAssertTrue(reports.all.allSatisfy { $0.total == store.totalBytes && $0.bytes <= store.totalBytes })
    try store.remove()
    XCTAssertNil(store.installed)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.path))
    try store.remove()
  }

  func testADamagedFileInstallsNothing() async throws {
    let store = try store(damage: true)
    do {
      try await store.install { _ in }
      XCTFail("A wrong checksum must fail.")
    } catch {
      XCTAssertEqual(error as? SpeakerModelError, .damaged("model/b.bin"))
    }
    XCTAssertNil(store.installed)
    XCTAssertEqual(leftovers(store), [])
  }

  func testCancelInstallsNothingAndAnOldUnfinishedDownloadIsCleanedUp() async throws {
    let store = try store()
    let stale = store.root.appending(path: ".incoming-old")
    try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await store.install { _ in }
    }
    do {
      try await task.value
      XCTFail("A cancelled install must throw.")
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)")
    }
    XCTAssertNil(store.installed)
    XCTAssertEqual(leftovers(store), [])
  }

  /// missing → downloading → ready → missing; a failed download offers Try Again.
  @MainActor
  func testSettingsStateFollowsDownloadAndRemove() async throws {
    let good = try store()
    let model = AppModel(preview: true, speakerModels: good)
    XCTAssertEqual(model.speakerModel, .missing)
    model.downloadSpeakerModel()
    guard case .downloading = model.speakerModel else { return XCTFail("\(model.speakerModel)") }
    try await until { model.speakerModel == .ready }
    model.removeSpeakerModel()
    XCTAssertEqual(model.speakerModel, .missing)
    XCTAssertNil(good.installed)

    let bad = AppModel(preview: true, speakerModels: try store(damage: true))
    bad.downloadSpeakerModel()
    try await until { if case .failed = bad.speakerModel { true } else { false } }
    XCTAssertEqual(bad.speakerModel, .failed(SpeakerModelError.damaged("model/b.bin").localizedDescription))
    XCTAssertTrue(AppModel(preview: true, speakerModels: try store()).speakerModel == .missing)

    var broken = try store()
    broken.prepare = { _ in throw SpeakerError.audioFormat }
    let unusable = AppModel(preview: true, speakerModels: broken)
    unusable.downloadSpeakerModel()
    try await until { if case .failed = unusable.speakerModel { true } else { false } }
    XCTAssertNil(broken.installed, "a model that does not load is deleted")
  }

  @MainActor
  private func until(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
      guard Date() < deadline else { return XCTFail("Timed out.") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}

private final class Reports: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [DownloadProgress] = []
  var all: [DownloadProgress] { lock.withLock { stored } }
  func add(_ progress: DownloadProgress) { lock.withLock { stored.append(progress) } }
}
