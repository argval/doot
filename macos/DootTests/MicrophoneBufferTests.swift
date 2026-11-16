import XCTest

@testable import Doot

/// The microphone store without a microphone: down-mix, block timing, and the memory bound.
final class MicrophoneBufferTests: XCTestCase {
  func testDownMixAveragesChannels() {
    XCTAssertEqual(MicrophoneBuffer.downMix([[0.2, -0.4], [0.6, 0.0]]), [0.4, -0.2])
    XCTAssertEqual(MicrophoneBuffer.downMix([[0.5, 0.25]]), [0.5, 0.25])
    XCTAssertEqual(MicrophoneBuffer.downMix([]), [])
  }

  func testReadsSplitABlockAndKeepTheTimeOfEachFirstFrame() {
    let buffer = MicrophoneBuffer(sampleRate: 1_000)
    buffer.append([1, 2, 3, 4, 5], nanoseconds: 1_000_000_000)
    var scratch = [Float](repeating: 0, count: 3)
    let first = buffer.read(into: &scratch)
    XCTAssertEqual(first?.count, 3)
    XCTAssertEqual(first?.nanoseconds, 1_000_000_000)
    XCTAssertEqual(scratch, [1, 2, 3])
    let second = buffer.read(into: &scratch)
    XCTAssertEqual(second?.count, 2)
    XCTAssertEqual(second?.nanoseconds, 1_003_000_000, "3 frames at 1 kHz are 3 ms.")
    XCTAssertEqual(Array(scratch.prefix(2)), [4, 5])
    XCTAssertNil(buffer.read(into: &scratch))
    XCTAssertEqual(buffer.callbackCount, 1)
    XCTAssertEqual(buffer.droppedFrames, 0)
  }

  func testAFullBufferDropsTheOldestFramesAndCountsThem() {
    let buffer = MicrophoneBuffer(sampleRate: 1_000, capacity: 4)
    buffer.append([1, 2, 3], nanoseconds: 0)
    buffer.append([4, 5, 6], nanoseconds: 3_000_000)
    XCTAssertEqual(buffer.droppedFrames, 2)
    var scratch = [Float](repeating: 0, count: 8)
    let first = buffer.read(into: &scratch)
    XCTAssertEqual(first?.count, 1)
    XCTAssertEqual(first?.nanoseconds, 2_000_000, "The kept frame keeps its own time.")
    XCTAssertEqual(scratch.first, 3)
    XCTAssertEqual(buffer.read(into: &scratch)?.count, 3)
    XCTAssertEqual(Array(scratch.prefix(3)), [4, 5, 6])
    buffer.append([Float](repeating: 0.1, count: 10), nanoseconds: 10_000_000)
    XCTAssertEqual(buffer.droppedFrames, 8, "One block larger than the bound keeps only its newest frames.")
    XCTAssertEqual(buffer.read(into: &scratch)?.nanoseconds, 16_000_000)
  }
}
