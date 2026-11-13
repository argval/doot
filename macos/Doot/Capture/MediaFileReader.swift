import AVFoundation
import CoreMedia
import Foundation

enum MediaFileError: LocalizedError, Equatable {
  case localFilesOnly, unreadable, noAudioTrack, protectedMedia, decoding(String)

  var errorDescription: String? {
    switch self {
    case .localFilesOnly: return "Choose a local audio or video file."
    case .unreadable: return "This file is missing, unreadable, or is not a media file."
    case .noAudioTrack: return "This file has no audio track."
    case .protectedMedia: return "DRM-protected media cannot be imported."
    case .decoding(let message): return "Could not decode the audio. \(message)"
    }
  }
}

/// A single-pass file sequence. Each next call decodes at most enough audio for one 50 ms chunk.
actor MediaFileReader: AsyncSequence {
  struct Chunk: Sendable {
    let samples: [Float]
    let positionMs: UInt64
  }
  typealias Element = Chunk
  nonisolated let duration: TimeInterval
  private nonisolated let decoder: MediaAudioDecoder

  nonisolated static func isLocalFile(_ url: URL) -> Bool {
    url.isFileURL && (url.host == nil || url.host == "" || url.host?.lowercased() == "localhost")
  }

  init(url: URL) async throws {
    guard Self.isLocalFile(url) else { throw MediaFileError.localFilesOnly }
    guard FileManager.default.isReadableFile(atPath: url.path) else { throw MediaFileError.unreadable }
    let asset = AVURLAsset(url: url)
    do {
      guard try await !asset.load(.hasProtectedContent) else { throw MediaFileError.protectedMedia }
      let tracks = try await asset.loadTracks(withMediaType: .audio)
      try Task.checkCancellation()
      guard let track = tracks.first else {
        guard try await asset.load(.isReadable) else { throw MediaFileError.unreadable }
        throw MediaFileError.noAudioTrack
      }
      let seconds = try await asset.load(.duration).seconds
      try Task.checkCancellation()
      guard seconds.isFinite, seconds >= 0 else { throw MediaFileError.unreadable }
      duration = seconds
      decoder = try MediaAudioDecoder(asset: asset, track: track)
    } catch let error as MediaFileError { throw error }
    catch is CancellationError { throw CancellationError() }
    catch { throw MediaFileError.unreadable }
  }

  struct AsyncIterator: AsyncIteratorProtocol {
    let reader: MediaFileReader
    mutating func next() async throws -> Chunk? { try await reader.next() }
  }

  nonisolated func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: self) }

  func next() async throws -> Chunk? {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let chunk = try decoder.next()
      try Task.checkCancellation()
      return chunk
    } onCancel: { self.decoder.cancel() }
  }

  nonisolated func cancel() { decoder.cancel() }
}

/// The lock guards the decode state. `cancel` can end a read in progress from any thread.
private final class MediaAudioDecoder: @unchecked Sendable {
  private enum State { case reading, finished, cancelled }
  private let lock = NSLock()
  private let reader: AVAssetReader
  private let output: AVAssetReaderTrackOutput
  private var state = State.reading
  private var pending: CMSampleBuffer?
  private var offset = 0

  init(asset: AVAsset, track: AVAssetTrack) throws {
    reader = try AVAssetReader(asset: asset)
    output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: 16_000,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 32,
      AVLinearPCMIsFloatKey: true,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ])
    guard reader.canAdd(output) else { throw MediaFileError.decoding("Unsupported audio track.") }
    reader.add(output)
    guard reader.startReading() else {
      throw MediaFileError.decoding(reader.error?.localizedDescription ?? "The reader could not start.")
    }
  }

  deinit { reader.cancelReading() }

  func next() throws -> MediaFileReader.Chunk? {
    try lock.withLock {
      if state == .cancelled { throw CancellationError() }
      guard state == .reading else { return nil }
      do {
        var samples: [Float] = []
        samples.reserveCapacity(800)
        var startSeconds: Double?
        while samples.count < 800 {
          if pending == nil {
            pending = output.copyNextSampleBuffer()
            offset = 0
          }
          guard let pending else {
            if reader.status == .failed {
              throw MediaFileError.decoding(reader.error?.localizedDescription ?? "The media reader failed.")
            }
            guard reader.status == .completed else {
              throw MediaFileError.decoding("The media reader stopped before the end of the file.")
            }
            state = .finished
            reader.cancelReading()
            break
          }
          guard let block = CMSampleBufferGetDataBuffer(pending) else {
            throw MediaFileError.decoding("The audio has no PCM data.")
          }
          let size = CMBlockBufferGetDataLength(block)
          guard size.isMultiple(of: MemoryLayout<Float>.size) else {
            throw MediaFileError.decoding("The PCM data has an invalid size.")
          }
          if size == 0 { self.pending = nil; continue }
          let time = CMSampleBufferGetPresentationTimeStamp(pending).seconds + Double(offset / 4) / 16_000
          guard time.isFinite, time >= 0, time * 1_000 < Double(UInt64.max) else {
            throw MediaFileError.decoding("The audio has no valid file position.")
          }
          if let startSeconds {
            let expected = startSeconds + Double(samples.count) / 16_000
            if abs(time - expected) > 1.0 / 16_000 { break }
          } else { startSeconds = time }
          let count = min(800 - samples.count, (size - offset) / MemoryLayout<Float>.size)
          let start = samples.count
          samples.append(contentsOf: repeatElement(0, count: count))
          if count > 0 {
            let status = samples.withUnsafeMutableBytes { bytes in
              CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: count * 4,
                                        destination: bytes.baseAddress!.advanced(by: start * 4))
            }
            guard status == kCMBlockBufferNoErr else { throw MediaFileError.decoding("Could not read PCM samples.") }
          }
          offset += count * 4
          if offset == size { self.pending = nil }
        }
        guard !samples.isEmpty else { return nil }
        return MediaFileReader.Chunk(samples: samples, positionMs: UInt64((startSeconds! * 1_000).rounded()))
      } catch {
        state = .finished
        pending = nil
        reader.cancelReading()
        throw error
      }
    }
  }

  /// `cancelReading` first and outside the lock: it ends a read that holds the lock.
  func cancel() {
    reader.cancelReading()
    lock.withLock {
      state = .cancelled
      pending = nil
    }
  }
}
