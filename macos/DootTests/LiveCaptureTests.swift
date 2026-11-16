import AudioToolbox
import DootCore
import XCTest

@testable import Doot

final class LiveCaptureTests: XCTestCase {
  func testTapFormatRejectsUnsupportedLayoutsAndRates() throws {
    var format = AudioStreamBasicDescription(
      mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
      mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
    try SystemAudioCapture.validate(format)
    format.mChannelsPerFrame = 2
    XCTAssertThrowsError(try SystemAudioCapture.validate(format))
    format.mChannelsPerFrame = 1
    format.mSampleRate = .nan
    XCTAssertThrowsError(try SystemAudioCapture.validate(format))
    format.mSampleRate = 48_000
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger
    XCTAssertThrowsError(try SystemAudioCapture.validate(format))
  }

  func testFirstSourceDelayIgnoresSilenceAndKeepsFirstOnset() throws {
    let journal = EventJournal { _ in }
    let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
    journal.recordCapturedAudio([0, 0.001], nanoseconds: now - 2_000_000_000, sampleRate: 48_000)
    journal.recordCapturedAudio([0, 0.02], nanoseconds: now - 1_000_000_000, sampleRate: 48_000)
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
    let delay = try XCTUnwrap(journal.firstSourceDelayMilliseconds)
    XCTAssertGreaterThan(delay, 900)
    XCTAssertLessThan(delay, 1_500)
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello world"))
    XCTAssertEqual(journal.firstSourceDelayMilliseconds, delay)
    XCTAssertEqual(journal.captionLag.count, 1)
  }

  func testNoDelayWithoutCapturedAudio() {
    let journal = EventJournal { _ in }
    journal.onEvent(event: .sourcePartial(segment: 1, committed: "", tentative: "hello"))
    XCTAssertNil(journal.firstSourceDelayMilliseconds)
  }
}
