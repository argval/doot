import Foundation
import UniformTypeIdentifiers

/// Why a URL import stopped before it became a local file import.
enum MediaDownloadError: LocalizedError, Equatable {
  case invalidURL, tooLargeOrRedirected, notAFile, webpage, network(String)

  var errorDescription: String? {
    switch self {
    case .invalidURL: return "Paste a direct HTTPS audio or video file URL."
    case .tooLargeOrRedirected:
      return "The media download exceeded 512 MB or its server redirected. Download the file yourself, then drop it here."
    case .notAFile: return "The media URL did not return a file. Redirects are not supported."
    case .webpage: return "This link opens a webpage, not an audio or video file."
    case .network(let message): return "The media download failed. \(message)"
    }
  }
}

/// Byte progress of one download. `total` is nil when the server does not say how large the file is.
struct DownloadProgress: Equatable, Sendable {
  let name: String
  var bytes: Int64 = 0
  var total: Int64?

  var fraction: Double? { total.flatMap { $0 > 0 ? min(1, Double(bytes) / Double($0)) : nil } }
  var text: String {
    let sofar = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    guard let total, let fraction else { return "Downloading \(name)… \(sofar)" }
    let all = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    return "Downloading \(name)… \(sofar) of \(all) · \(Int(fraction * 100))%"
  }
}

/// Fetches one remote media file to disk. The pure decision functions are kept apart from the
/// network code so tests can call them without a connection.
enum MediaDownload {
  static let maxBytes: Int64 = 512 * 1024 * 1024

  /// Turns pasted text into a URL, or `nil` when it fails `isAllowed`.
  static func parse(_ text: String) -> URL? {
    URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { isAllowed($0) ? $0 : nil }
  }

  /// Only a public-looking HTTPS host passes. Names that point at this Mac or a local network, and
  /// numeric addresses, are refused. This is a first filter; it does not resolve names.
  static func isAllowed(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
      var host = url.host(percentEncoded: false)?.lowercased() else { return false }
    if host.hasSuffix(".") { host.removeLast() }
    guard !host.isEmpty, host != "localhost", !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
      !host.contains(":"), !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
    return true
  }

  /// A download is too large when the bytes so far, or the length the server announced, pass the limit.
  static func exceedsLimit(written: Int64, expected: Int64) -> Bool { written > maxBytes || expected > maxBytes }

  /// The error for a response that is not a media file, or `nil` when the response may continue.
  static func rejection(status: Int, mimeType: String?) -> MediaDownloadError? {
    if status != 200 { return .notAFile }
    if mimeType?.lowercased() == "text/html" { return .webpage }
    return nil
  }

  /// The remote file name, made safe to use as one path component. The extension comes from the URL
  /// path first, and from the MIME type when the path has none.
  static func fileName(for url: URL, mimeType: String?) -> String {
    var name = url.lastPathComponent
    if name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains("\0") { name = "media" }
    if name.count > 120 { name = String(name.prefix(120)) }
    if (name as NSString).pathExtension.isEmpty,
      let ext = mimeType.flatMap({ UTType(mimeType: $0) })?.preferredFilenameExtension {
      name += "." + ext
    }
    return name
  }

  /// Deletes a downloaded file and its private folder. Returns a message when that fails.
  static func remove(_ file: URL) -> String? {
    let folder = file.deletingLastPathComponent()
    let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    // Only a folder made by `download` is removed, never a folder the user chose.
    guard folder.deletingLastPathComponent().resolvingSymlinksInPath() == temp else {
      return removeItem(file)
    }
    return removeItem(folder)
  }

  private static func removeItem(_ url: URL) -> String? {
    do {
      try FileManager.default.removeItem(at: url)
      return nil
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return nil
    } catch {
      return "Could not delete the downloaded file. \(error.localizedDescription)"
    }
  }

  /// Streams `url` to `temporaryDirectory/<UUID>/<remote name>` and returns that file. Cancelling the
  /// calling task cancels the transfer and throws `CancellationError`.
  static func download(
    _ url: URL, progress: @escaping @Sendable (DownloadProgress) -> Void
  ) async throws -> URL {
    let delegate = DownloadDelegate(url: url, progress: progress)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = 1_800
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.downloadTask(with: url)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { delegate.start(task, $0) }
    } onCancel: { task.cancel() }
  }
}

/// Enforces the size limit and the no-redirect rule while the file streams to disk.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let url: URL
  private let progress: @Sendable (DownloadProgress) -> Void
  private let lock = NSLock()
  private var continuation: CheckedContinuation<URL, Error>?
  private(set) var failure: MediaDownloadError?
  private var file: URL?
  private var lastReport = Date.distantPast

  init(url: URL, progress: @escaping @Sendable (DownloadProgress) -> Void) {
    self.url = url
    self.progress = progress
  }

  func start(_ task: URLSessionTask, _ continuation: CheckedContinuation<URL, Error>) {
    lock.withLock { self.continuation = continuation }
    task.resume()
  }

  /// The first failure wins, so a later cancel error cannot hide the real reason.
  private func fail(_ error: MediaDownloadError, cancelling task: URLSessionTask) {
    lock.withLock { if failure == nil { failure = error } }
    task.cancel()
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
  ) {
    fail(.tooLargeOrRedirected, cancelling: task)
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    if MediaDownload.exceedsLimit(written: totalBytesWritten, expected: totalBytesExpectedToWrite) {
      return fail(.tooLargeOrRedirected, cancelling: downloadTask)
    }
    if let http = downloadTask.response as? HTTPURLResponse,
      let error = MediaDownload.rejection(status: http.statusCode, mimeType: http.mimeType) {
      return fail(error, cancelling: downloadTask)
    }
    // About ten updates a second are enough to draw a progress bar.
    let now = Date()
    let due = lock.withLock { () -> Bool in
      guard now.timeIntervalSince(lastReport) >= 0.1 else { return false }
      lastReport = now
      return true
    }
    guard due else { return }
    let name = MediaDownload.fileName(for: url, mimeType: downloadTask.response?.mimeType)
    progress(DownloadProgress(name: name, bytes: totalBytesWritten,
      total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil))
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let http = downloadTask.response as? HTTPURLResponse else {
      return fail(.notAFile, cancelling: downloadTask)
    }
    if let error = MediaDownload.rejection(status: http.statusCode, mimeType: http.mimeType) {
      return fail(error, cancelling: downloadTask)
    }
    // The system deletes `location` when this method returns, so the move happens here.
    do {
      let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      let destination = folder.appending(path: MediaDownload.fileName(for: url, mimeType: http.mimeType))
      try FileManager.default.moveItem(at: location, to: destination)
      lock.withLock { file = destination }
    } catch {
      fail(.network(error.localizedDescription), cancelling: downloadTask)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let (continuation, failure, file) = lock.withLock { () -> (CheckedContinuation<URL, Error>?, MediaDownloadError?, URL?) in
      defer { self.continuation = nil }
      return (self.continuation, self.failure, self.file)
    }
    // A file moved just before a cancel or failure has no owner, so it is removed here.
    if let file, failure != nil || error != nil, let problem = MediaDownload.remove(file) { NSLog("Doot: %@", problem) }
    if let failure { continuation?.resume(throwing: failure) }
    else if let error {
      let cancelled = (error as? URLError)?.code == .cancelled
      continuation?.resume(throwing: cancelled ? CancellationError() : MediaDownloadError.network(error.localizedDescription))
    } else if let file { continuation?.resume(returning: file) }
    else { continuation?.resume(throwing: MediaDownloadError.notAFile) }
  }
}
