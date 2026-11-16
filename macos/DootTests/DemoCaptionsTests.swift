import DootCore
import XCTest

@testable import Doot

/// The sample caption preview must look like a real session and must not start a real capture.
@MainActor
final class DemoCaptionsTests: XCTestCase {
  private func until(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(3)
    while !condition() {
      guard Date() < deadline else { return XCTFail("Timed out waiting for \(what).") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testScriptFollowsTheEngineEventRules() throws {
    for translating in [true, false] {
      let journal = EventJournal { _ in }
      var store = CaptionStore()
      for step in DemoCaptions.script(translating: translating, speakers: true) {
        journal.onEvent(event: step.event)
        XCTAssertTrue(store.accept(step.event), "The store rejected \(step.event).")
      }
      try journal.verify()
      XCTAssertTrue(journal.isComplete(quiet: 0))
      XCTAssertEqual(store.lines.map(\.speaker), [1, 2, 3], "Each sample line shows one speaker colour.")
    }
  }

  func testSourceShowsAStablePartAndALighterTail() {
    var store = CaptionStore()
    var sawSplit = false
    for step in DemoCaptions.script(translating: false) {
      store.accept(step.event)
      guard case .sourcePartial(1, let committed, let tentative) = step.event else { continue }
      sawSplit = sawSplit || (!committed.isEmpty && !tentative.isEmpty)
      XCTAssertEqual(store.lines[0].text, committed + tentative)
    }
    XCTAssertTrue(sawSplit, "The sample shows a stable part with a tentative tail.")
    XCTAssertEqual(store.lines[0].sourceTentative, "", "The final leaves no tentative tail.")
  }

  func testTranslationGrowsAsTentativeTextBeforeItsFinal() {
    var store = CaptionStore()
    var lengths: [Int] = []
    for step in DemoCaptions.script(translating: true) {
      store.accept(step.event)
      guard case .translation(1, _, _, let status, _) = step.event else { continue }
      let line = store.lines[0]
      if status == .tentative {
        XCTAssertTrue(line.isLive)
        lengths.append(line.text.count)
      } else {
        XCTAssertFalse(line.isLive)
      }
    }
    XCTAssertGreaterThan(lengths.count, 2)
    XCTAssertEqual(lengths, lengths.sorted())
    XCTAssertTrue(store.lines.contains { !$0.tentative.isEmpty } == false, "Finals leave no tentative tail.")
  }

  func testRunWithTranslationShowsTranslatedLinesWithSource() async throws {
    let model = AppModel(preview: true) { _, _, _, _ in XCTFail("The sample captions must not start a capture.") }
    model.updatePreferences { $0.translateEnabled = true }
    model.demoTimeScale = 0.01
    model.startDemo()
    XCTAssertEqual(model.snapshot.phase, .demo)
    XCTAssertEqual(model.captureLabel, "Stop Preview")
    XCTAssertTrue(model.languagesLocked)
    try await until("end of the sample") { model.snapshot.phase == .idle }
    XCTAssertEqual(model.snapshot.lines.count, 3)
    XCTAssertTrue(model.snapshot.lines.allSatisfy { $0.translationFinal && !$0.isLive && !$0.sourceText.isEmpty })
    XCTAssertTrue(model.snapshot.lines.allSatisfy { $0.sourceText != $0.text })
  }

  func testRunWithoutTranslationShowsSourceOnly() async throws {
    let model = AppModel(preview: true) { _, _, _, _ in XCTFail("The sample captions must not start a capture.") }
    model.demoTimeScale = 0.01
    model.startDemo()
    try await until("end of the sample") { model.snapshot.phase == .idle }
    XCTAssertEqual(model.snapshot.lines.count, 3)
    XCTAssertTrue(model.snapshot.lines.allSatisfy { !$0.hasTranslation && $0.sourceFinal && !$0.isLive })
  }

  func testStopEndsTheRunAndClearsTheCaptions() async throws {
    let model = AppModel(preview: true) { _, _, _, _ in XCTFail("The sample captions must not start a capture.") }
    model.demoTimeScale = 0.01
    model.startDemo()
    try await until("first caption") { !model.snapshot.lines.isEmpty }
    model.toggleDemo()
    XCTAssertEqual(model.snapshot.phase, .idle)
    XCTAssertTrue(model.snapshot.lines.isEmpty)
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(model.snapshot.lines.isEmpty, "A stopped run must not add more captions.")
  }

  func testRealCaptureCannotStartDuringTheSampleCaptions() {
    let calls = DemoCallCounter()
    let model = AppModel { _, _, _, _ in calls.increment() }
    model.startDemo()
    model.start()
    XCTAssertEqual(model.snapshot.phase, .demo)
    model.toggleCapture()
    XCTAssertEqual(model.snapshot.phase, .idle, "The capture control stops the sample captions first.")
    XCTAssertEqual(calls.value, 0, "No engine settings, key, or History folder are ever made.")
  }

  func testSampleCaptionsCannotStartDuringARealCapture() async throws {
    let model = AppModel { _, journal, _, _ in
      while true {
        try journal.checkCancellation()
        Thread.sleep(forTimeInterval: 0.005)
      }
    }
    model.start()
    model.startDemo()
    XCTAssertEqual(model.snapshot.phase, .starting)
    model.stop()
    try await until("idle") { model.snapshot.phase == .idle }
  }
}

private final class DemoCallCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.lock(); count += 1; lock.unlock() }
  var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
