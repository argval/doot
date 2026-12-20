import Foundation

/// One bounded queue for a single audio consumer. The lock protects only queue bookkeeping.
final class AudioChunkQueue: @unchecked Sendable {
  struct Chunk: Sendable {
    let samples: [Float]
    let startFrame: UInt64
    /// The speech clock can jump on resume while the model's frame count stays continuous.
    let positionMs: UInt64?
  }

  private enum State { case open, finishing, cancelled }
  private let lock = NSLock()
  private var state = State.open
  private var slots: [Chunk?]
  private var head = 0
  private var count = 0
  private var nextFrame: UInt64 = 0
  private var dropped: UInt64 = 0
  private var consumer: CheckedContinuation<Chunk?, Never>?
  private var producers: [CheckedContinuation<Void, Never>] = []

  init(capacity: Int = 8) {
    precondition(capacity > 0)
    slots = Array(repeating: nil, count: capacity)
  }

  var droppedFrames: UInt64 { lock.withLock { dropped } }

  /// Live input never waits for capacity. A full queue loses its oldest chunk.
  func push(_ samples: [Float], positionMs: UInt64? = nil) {
    lock.withLock {
      guard state == .open, !samples.isEmpty else { return }
      if count == slots.count {
        dropped += UInt64(slots[head]!.samples.count)
        slots[head] = nil
        head = (head + 1) % slots.count
        count -= 1
      }
      append(samples, positionMs: positionMs)
    }
  }

  /// File producers must call this in sequence. Cancellation closes the whole audio session.
  func feed(_ samples: [Float], startFrame: UInt64? = nil, positionMs: UInt64? = nil) async throws {
    try await withTaskCancellationHandler {
      while true {
        try Task.checkCancellation()
        let accepted = try lock.withLock {
          guard state == .open else { throw CancellationError() }
          guard count < slots.count else { return false }
          if !samples.isEmpty {
            if let startFrame { nextFrame = startFrame }
            append(samples, positionMs: positionMs)
          }
          return true
        }
        if accepted { return }
        await withCheckedContinuation { continuation in
          lock.withLock {
            if state != .open || count < slots.count { continuation.resume() }
            else { producers.append(continuation) }
          }
        }
      }
    } onCancel: { self.cancel() }
  }

  func next() async -> Chunk? {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        lock.withLock {
          if count > 0 {
            let chunk = slots[head]
            slots[head] = nil
            head = (head + 1) % slots.count
            count -= 1
            let waiting = producers
            producers.removeAll()
            continuation.resume(returning: chunk)
            for producer in waiting { producer.resume() }
          } else if state != .open { continuation.resume(returning: nil) }
          else {
            precondition(consumer == nil, "Audio has one consumer.")
            consumer = continuation
          }
        }
      }
    } onCancel: { self.cancel() }
  }

  func finish() { close(cancelled: false) }
  func cancel() { close(cancelled: true) }

  private func append(_ samples: [Float], positionMs: UInt64?) {
    let chunk = Chunk(samples: samples, startFrame: nextFrame, positionMs: positionMs)
    nextFrame += UInt64(samples.count)
    if let consumer {
      self.consumer = nil
      consumer.resume(returning: chunk)
    } else {
      slots[(head + count) % slots.count] = chunk
      count += 1
    }
  }

  private func close(cancelled: Bool) {
    lock.withLock {
      if cancelled {
        state = .cancelled
        slots = Array(repeating: nil, count: slots.count)
        count = 0
      } else if state == .open { state = .finishing }
      consumer?.resume(returning: nil)
      consumer = nil
      for producer in producers { producer.resume() }
      producers.removeAll()
    }
  }
}
