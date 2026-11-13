import AppKit
import DootCore
import UniformTypeIdentifiers

/// Changes the extension before Save, so the system checks the exact destination for overwrite.
@MainActor
final class SubtitleSavePanel: NSObject {
  private let panel = NSSavePanel()
  private let formats = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
  private let summary: HistorySummary
  private var format: ExportFormat { formats.indexOfSelectedItem == 1 ? .vtt : .srt }

  init(summary: HistorySummary) {
    self.summary = summary
    super.init()
    formats.addItems(withTitles: ["SubRip (.srt)", "WebVTT (.vtt)"])
    formats.setAccessibilityLabel("Subtitle format")
    formats.target = self
    formats.action = #selector(changeFormat)
    panel.accessoryView = formats
    panel.title = "Save subtitles"
    panel.allowsOtherFileTypes = false
    panel.isExtensionHidden = false
    changeFormat()
  }

  func choose() -> (URL, ExportFormat)? {
    guard panel.runModal() == .OK, let url = panel.url else { return nil }
    return (url, format)
  }

  @objc private func changeFormat() {
    let ext = HistoryExport.fileExtension(format)
    panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
    if panel.nameFieldStringValue.isEmpty {
      panel.nameFieldStringValue = HistoryExport.fileName(for: summary, format: format)
    } else {
      panel.nameFieldStringValue = (panel.nameFieldStringValue as NSString).deletingPathExtension + "." + ext
    }
  }
}
