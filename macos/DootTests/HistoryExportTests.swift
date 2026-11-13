import DootCore
import XCTest

@testable import Doot

final class HistoryExportTests: XCTestCase {
  private func summary(dst: String?) -> HistorySummary {
    // 2026-11-12 14:30:00 UTC.
    HistorySummary(
      id: "a", title: "", srcLang: "es", dstLang: dst, startedAtMs: 1_794_493_800_000,
      segmentCount: 1, preview: "")
  }

  func testFileNameHasDateTimeAndLanguagePair() {
    let utc = TimeZone(identifier: "UTC")!
    XCTAssertEqual(
      HistoryExport.fileName(for: summary(dst: "en"), format: .srt, timeZone: utc),
      "doot-20261112-1430-es-en.srt")
  }

  func testWebVTTHasItsOwnExtension() {
    XCTAssertEqual(HistoryExport.fileExtension(.vtt), "vtt")
    let utc = TimeZone(identifier: "UTC")!
    XCTAssertEqual(
      HistoryExport.fileName(for: summary(dst: "en"), format: .vtt, timeZone: utc),
      "doot-20261112-1430-es-en.vtt")
  }

  func testFileNameForTranscriptionHasOnlyTheSourceLanguage() {
    let utc = TimeZone(identifier: "UTC")!
    XCTAssertEqual(
      HistoryExport.fileName(for: summary(dst: nil), format: .json, timeZone: utc),
      "doot-20261112-1430-es.json")
  }
}
