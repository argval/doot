import CryptoKit
import Foundation

/// Why the speaker model download stopped.
enum SpeakerModelError: LocalizedError, Equatable {
  case network(String), damaged(String), disk(String), unusable(String)

  var errorDescription: String? {
    switch self {
    case .network(let message): return "The speaker model download failed. \(message)"
    case .damaged(let name): return "The downloaded file \(name) was damaged. Try again."
    case .unusable(let message): return "The speaker model does not work on this Mac. \(message)"
    case .disk(let message): return "Doot could not save the speaker model. \(message)"
    }
  }
}

/// One file of the speaker model: where it is in the model repository, where it goes on this Mac,
/// and its size and SHA-256, which pin the exact file.
struct SpeakerModelFile: Sendable {
  let remote: String
  let local: String
  let bytes: Int64
  let sha256: String
}

/// The speaker model on this Mac. Only `install` uses the network. It downloads every file into a
/// hidden folder, checks each checksum, and then moves the folder into place in one step, so a
/// cancelled or damaged download never looks installed.
struct SpeakerModelStore: Sendable {
  /// `<Application Support>/<bundle id>/SpeakerModel`, beside History.
  let root: URL
  /// The model repository at one fixed revision.
  let base: URL
  /// The folder name of this model version inside `root`.
  let version: String
  let files: [SpeakerModelFile]
  /// Loads the installed model once. The first load on a Mac takes about 10 s while Core ML
  /// prepares it; macOS keeps the result, so later sessions start at once. Tests replace it.
  var prepare: @Sendable (URL) async throws -> Void = { _ = try await SpeakerModel.load(from: $0) }

  /// NVIDIA Nemotron 3 Diarization, CoreML port by FluidInference: the 8-bit `fast32-split-w8a8`
  /// build (`SpeakerModel.config`), about 102 MB.
  static func standard(root: URL) -> SpeakerModelStore {
    let bundle = "Nemotron3Diarizer_s32_split_w8a8.mlmodelc"
    let repo = "split/\(bundle)"
    return SpeakerModelStore(
      root: root,
      base: URL(string: "https://huggingface.co/FluidInference/nemotron-3-diarization-coreml/resolve/25a90f97f254428d4b30374b76af9c74fdee8327")!,
      version: "nemotron3-s32-w8a8-25a90f9",
      files: [
        SpeakerModelFile(remote: "learnable_sil_emb.bin", local: "learnable_sil_emb.bin", bytes: 2_048,
          sha256: "d4417b3c0eabdf7c47032fac2b5b5a7ee83d819a6ddda8fd8eaf74e2b5cc4ac7"),
        SpeakerModelFile(remote: "pre_encode_proj_t.bin", local: "pre_encode_proj_t.bin", bytes: 2_097_152,
          sha256: "eb15b89e7af9813331a7d8db02e83e30bf97463d272c748e72086bafd4e81c60"),
        SpeakerModelFile(remote: "\(repo)/model.mil", local: "\(bundle)/model.mil", bytes: 759_102,
          sha256: "560f87a4a5124712d51ac7aecfee9a97278cac9087919719b031917a0160b508"),
        SpeakerModelFile(remote: "\(repo)/coremldata.bin", local: "\(bundle)/coremldata.bin", bytes: 603,
          sha256: "b349771fbdb19443fb0af32b6c061fdb183d58e54c0b6376c2fbdca0a9941b70"),
        SpeakerModelFile(remote: "\(repo)/analytics/coremldata.bin", local: "\(bundle)/analytics/coremldata.bin", bytes: 243,
          sha256: "3241bd5be194abbf0f625be8bd639b5c2035359594a6a513d70e9159e294ce39"),
        SpeakerModelFile(remote: "\(repo)/weights/weight.bin", local: "\(bundle)/weights/weight.bin", bytes: 99_237_504,
          sha256: "99e2ae43ac6a513abf99951b35a75fb6bc51d2287c3c1af48a9657d917e57aed"),
      ])
  }

  var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

  /// The installed model folder, or nil. Checks that every file is there with its size; the
  /// checksums were checked when the files were installed.
  var installed: URL? {
    let folder = root.appending(path: version, directoryHint: .isDirectory)
    let complete = files.allSatisfy { file in
      let size = (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: file.local).path)[.size]) as? Int64
      return size == file.bytes
    }
    return complete ? folder : nil
  }

  /// Downloads and installs the model. Cancelling the calling task stops the download and throws
  /// `CancellationError`. Either way, nothing partial is left behind.
  func install(progress: @escaping @Sendable (DownloadProgress) -> Void) async throws {
    let manager = FileManager.default
    let incoming = root.appending(path: ".incoming-\(UUID().uuidString)", directoryHint: .isDirectory)
    do {
      try manager.createDirectory(at: root, withIntermediateDirectories: true)
      removeLeftovers()
      try manager.createDirectory(at: incoming, withIntermediateDirectories: false)
      var done: Int64 = 0
      for file in files {
        try Task.checkCancellation()
        try await fetch(file, into: incoming, done: done, progress: progress)
        done += file.bytes
      }
      let target = root.appending(path: version, directoryHint: .isDirectory)
      if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
      try manager.moveItem(at: incoming, to: target)
      // An older model version is no longer used: free its space.
      for item in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
      where item.lastPathComponent != version { discard(item) }
    } catch {
      discard(incoming)
      if error is CancellationError || error is SpeakerModelError { throw error }
      if (error as? URLError)?.code == .cancelled { throw CancellationError() }
      if let error = error as? URLError { throw SpeakerModelError.network(error.localizedDescription) }
      throw SpeakerModelError.disk(error.localizedDescription)
    }
  }

  /// Deletes every installed version and any unfinished download.
  func remove() throws {
    do {
      try FileManager.default.removeItem(at: root)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    }
  }

  /// Streams one file to disk and hashes it on the way. The pinned size and checksum decide
  /// whether the file is right, so a redirect to the host's download servers is safe.
  private func fetch(_ file: SpeakerModelFile, into folder: URL, done: Int64,
                     progress: @escaping @Sendable (DownloadProgress) -> Void) async throws {
    let destination = folder.appending(path: file.local)
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
      throw SpeakerModelError.disk("Cannot create \(file.local).")
    }
    let handle = try FileHandle(forWritingTo: destination)
    defer { try? handle.close() }
    let (bytes, response) = try await URLSession.shared.bytes(from: base.appending(path: file.remote))
    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
      throw SpeakerModelError.network("The server answered with status \(http.statusCode).")
    }
    var hash = SHA256()
    var written: Int64 = 0
    var buffer: [UInt8] = []
    buffer.reserveCapacity(1 << 20)
    var lastReport = Date.distantPast
    func flush() throws {
      hash.update(data: buffer)
      try handle.write(contentsOf: buffer)
      written += Int64(buffer.count)
      buffer.removeAll(keepingCapacity: true)
      // A wrong file must not fill the disk before its checksum fails.
      if written > file.bytes { throw SpeakerModelError.damaged(file.local) }
      if Date().timeIntervalSince(lastReport) >= 0.1 {
        lastReport = Date()
        progress(DownloadProgress(name: "speaker model", bytes: done + written, total: totalBytes))
      }
    }
    for try await byte in bytes {
      buffer.append(byte)
      if buffer.count == 1 << 20 { try flush() }
    }
    try flush()
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard written == file.bytes, digest == file.sha256 else { throw SpeakerModelError.damaged(file.local) }
  }

  /// A quit or crash during a download can leave a hidden folder. The next download removes it.
  private func removeLeftovers() {
    let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    for item in items where item.lastPathComponent.hasPrefix(".incoming-") { discard(item) }
  }

  private func discard(_ folder: URL) {
    do {
      try FileManager.default.removeItem(at: folder)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
    } catch {
      NSLog("Doot: could not delete an unfinished speaker model download. %@", error.localizedDescription)
    }
  }
}

/// Where the speaker model is, as Settings shows it.
enum SpeakerModelState: Equatable {
  case missing
  case downloading(DownloadProgress)
  case ready
  case failed(String)
}
