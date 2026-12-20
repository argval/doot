import XCTest

@testable import Doot

final class AudioChunkQueueTests: XCTestCase {
  func testFilePositionsPreserveGapsWithoutDroppingAudio() async throws {
    let queue = AudioChunkQueue(capacity: 2)
    try await queue.feed([1, 2], startFrame: 16_000)
    try await queue.feed([3], startFrame: 32_000)
    queue.finish()
    let first = await queue.next(), second = await queue.next()
    XCTAssertEqual(first?.startFrame, 16_000)
    XCTAssertEqual(second?.startFrame, 32_000)
    XCTAssertEqual(first?.samples, [1, 2])
    XCTAssertEqual(queue.droppedFrames, 0)
  }
  func testLiveOverflowDropsOldestAndPreservesAudioPositions() async {
    let queue = AudioChunkQueue(capacity: 2)
    queue.push([1, 1])
    queue.push([2, 2, 2], positionMs: 900)
    queue.push([3])
    queue.finish()
    let second = await queue.next(), third = await queue.next(), end = await queue.next()
    XCTAssertEqual(second?.samples, [2, 2, 2])
    XCTAssertEqual(second?.startFrame, 2)
    XCTAssertEqual(second?.positionMs, 900)
    XCTAssertEqual(third?.samples, [3])
    XCTAssertEqual(third?.startFrame, 5)
    XCTAssertEqual(queue.droppedFrames, 2)
    XCTAssertNil(end)
  }

  func testFileFeedWaitsForSpaceWithoutLosingSamples() async throws {
    let queue = AudioChunkQueue(capacity: 1)
    let producer = Task {
      for value in 0..<100 { try await queue.feed([Float(value)]) }
      queue.finish()
    }
    var values: [Float] = []
    while let chunk = await queue.next() { values.append(contentsOf: chunk.samples) }
    try await producer.value
    XCTAssertEqual(values, (0..<100).map(Float.init))
    XCTAssertEqual(queue.droppedFrames, 0)
  }

  func testCancellationReleasesWaitingConsumerAndIgnoresLaterPushes() async {
    let queue = AudioChunkQueue(capacity: 1)
    let consumer = Task { await queue.next() }
    consumer.cancel()
    let result = await consumer.value
    XCTAssertNil(result)
    queue.push([1])
    let after = await queue.next()
    XCTAssertNil(after)
  }

  func testCancellationReleasesFileProducerWaitingForCapacity() async {
    let queue = AudioChunkQueue(capacity: 1)
    queue.push([1])
    let producer = Task { try await queue.feed([2]) }
    producer.cancel()
    do { try await producer.value; XCTFail("Cancelled feed must throw.") }
    catch { XCTAssertTrue(error is CancellationError) }
    let result = await queue.next()
    XCTAssertNil(result)
  }
}
