import AVFoundation
import CoreVideo
import XCTest

@testable import Doot

enum AppleTestMedia {
  static var englishURL: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("testdata/en.wav")
  }
}

final class MediaFileReaderTests: XCTestCase {
  func testDecodesWAVIntoMonoFloatChunksAt16kHz() async throws {
    let reader = try await MediaFileReader(url: AppleTestMedia.englishURL)
    var frames = 0
    var previous: UInt64?
    for try await chunk in reader {
      XCTAssertFalse(chunk.samples.isEmpty)
      XCTAssertLessThanOrEqual(chunk.samples.count, 800)
      XCTAssertEqual(chunk.positionMs, UInt64(frames) * 1_000 / 16_000)
      if let previous { XCTAssertGreaterThan(chunk.positionMs, previous) }
      XCTAssertTrue(chunk.samples.allSatisfy(\.isFinite))
      previous = chunk.positionMs
      frames += chunk.samples.count
    }
    XCTAssertGreaterThan(frames, 0)
    XCTAssertEqual(Double(frames), reader.duration * 16_000, accuracy: 2)
  }

  func testRejectsRemoteMissingAndNonMediaFiles() async throws {
    do {
      _ = try await MediaFileReader(url: URL(string: "file://remote.example/audio.wav")!)
      XCTFail("Remote file hosts must be rejected.")
    } catch { XCTAssertEqual(error as? MediaFileError, .localFilesOnly) }
    do {
      _ = try await MediaFileReader(url: URL(string: "https://example.com/audio.wav")!)
      XCTFail("Remote URLs must be rejected.")
    } catch { XCTAssertEqual(error as? MediaFileError, .localFilesOnly) }
    do {
      _ = try await MediaFileReader(url: URL(fileURLWithPath: "/missing-\(UUID()).wav"))
      XCTFail("Missing files must be rejected.")
    } catch { XCTAssertEqual(error as? MediaFileError, .unreadable) }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
    try Data("not media".utf8).write(to: url)
    defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: url)) }
    do {
      _ = try await MediaFileReader(url: url)
      XCTFail("Text files must be rejected.")
    } catch { XCTAssertEqual(error as? MediaFileError, .unreadable) }
  }

  func testVideoWithoutAudioReportsNoAudioTrack() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
    defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: url)) }
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 16, AVVideoHeightKey: 16,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
      kCVPixelBufferWidthKey as String: 16, kCVPixelBufferHeightKey as String: 16,
    ])
    writer.add(input)
    XCTAssertTrue(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    var buffer: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32ARGB, nil, &buffer), kCVReturnSuccess)
    XCTAssertTrue(adaptor.append(try XCTUnwrap(buffer), withPresentationTime: .zero))
    input.markAsFinished()
    await writer.finishWriting()
    XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
    do {
      _ = try await MediaFileReader(url: url)
      XCTFail("A silent video must report a missing audio track.")
    } catch { XCTAssertEqual(error as? MediaFileError, .noAudioTrack) }
  }

  func testCancelMidFileStopsFurtherReads() async throws {
    let reader = try await MediaFileReader(url: AppleTestMedia.englishURL)
    let first = try await reader.next()
    XCTAssertEqual(first?.positionMs, 0)
    reader.cancel()
    do { _ = try await reader.next(); XCTFail("A cancelled reader must stop.") }
    catch { XCTAssertTrue(error is CancellationError) }
  }

  func testResamplesStereo48kHzFile() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: url)) }
    let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9_600))
    buffer.frameLength = buffer.frameCapacity
    let channels = try XCTUnwrap(buffer.floatChannelData)
    for frame in 0..<9_600 { channels[0][frame] = 0.1; channels[1][frame] = 0.2 }
    do {
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }
    let reader = try await MediaFileReader(url: url)
    var samples: [Float] = []
    for try await chunk in reader { samples.append(contentsOf: chunk.samples) }
    XCTAssertEqual(samples.count, 3_200)
    XCTAssertEqual(reader.duration, 0.2, accuracy: 0.001)
    XCTAssertTrue(samples.allSatisfy(\.isFinite))
    let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    XCTAssertGreaterThan(rms, 0.05)
    XCTAssertLessThan(rms, 0.4)
  }

  func testTaskCancellationStopsReader() async throws {
    let reader = try await MediaFileReader(url: AppleTestMedia.englishURL)
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await reader.next()
    }
    do { _ = try await task.value; XCTFail("Cancelled task must stop reading.") }
    catch { XCTAssertTrue(error is CancellationError) }
    do { _ = try await reader.next(); XCTFail("The cancelled reader must release the file.") }
    catch { XCTAssertTrue(error is CancellationError) }
  }
}
