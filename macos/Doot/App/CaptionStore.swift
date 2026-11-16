import DootCore
import Foundation

/// idle/failed → starting → capturing ⇄ paused → stopping → idle/failed; idle/failed → demo → idle.
/// idle/failed → importing(preparing → reading ⇄ paused → finishing) → idle/failed.
/// idle/failed → downloading → importing(preparing …), or → idle/failed when the download ends.
/// Cancel moves any import to stopping → idle, and a download straight to idle.
/// Running states exclude all other starts.
enum CapturePhase: String {
  case idle, starting, capturing, paused, stopping, failed
  case preparingImport = "preparing import"
  case importing
  case importPaused = "import paused"
  case finishingImport = "finishing import"
  case demo = "sample captions"
  case downloading
  var isImport: Bool { self == .preparingImport || self == .importing || self == .importPaused || self == .finishingImport }
  var isPaused: Bool { self == .paused || self == .importPaused }
  var isActive: Bool { self == .starting || self == .capturing || self == .paused || self == .stopping || self == .downloading || isImport }
  /// A real capture or the sample captions run, so the capture control means "stop".
  var isRunning: Bool { isActive || self == .demo }
}

/// What the user can do about a failure. The UI shows a matching button.
enum FailureRecovery: Equatable {
  case audioPermissions, microphonePermission, retry, history
}

struct CaptionFailure: Equatable {
  let message: String
  var recovery: FailureRecovery?
}

/// Keeps source and translation tracks separate so a source final cannot seal a translation early.
/// Each track has a committed (stable) part that only grows and a tentative tail.
struct CaptionLine: Identifiable, Equatable {
  let id: UInt64
  var sourceCommitted = ""
  var sourceTentative = ""
  var committed = ""
  var tentative = ""
  var sourceFinal = false
  var translationFinal = false
  var revision: UInt32?
  var updatedAt = Date()
  var faded = false
  /// Who spoke a finished line, counted from 1. `nil` until the core labels it.
  var speaker: UInt8?
  var sourceText: String { sourceCommitted + sourceTentative }
  var hasTranslation: Bool { !committed.isEmpty || !tentative.isEmpty }
  var text: String { hasTranslation ? committed + tentative : sourceText }
  var isLive: Bool { !(translationFinal || (sourceFinal && !hasTranslation)) }
}

struct SessionSnapshot {
  var phase: CapturePhase = .idle
  var lines: [CaptionLine] = []
  var failure: CaptionFailure?
  /// Capture runs but only digital silence arrives. Nothing may be playing, or access may be denied.
  var audioWarning: CaptionFailure?
  var notice: String?
  /// Why the capture is paused, when Doot paused it. The user's own pause has no reason.
  var pauseReason: String?
  var fileImport: ImportProgress?
  /// Bytes received while the phase is `.downloading`.
  var download: DownloadProgress?
  /// Whole seconds live captions run behind, for the overlay's late note. `nil` hides it.
  var lateSeconds: Int?
  /// What name learning knows, for the menu: "Listening to: Arsenal vs Chelsea · 28 names".
  var listeningTo: String?

  /// The menu line for a `context` event. `nil` when nothing is known yet.
  static func listeningTo(title: String, names: UInt32) -> String? {
    let count = names == 1 ? "1 name" : "\(names) names"
    switch (title.isEmpty, names == 0) {
    case (true, true): return nil
    case (true, false): return "Learned \(count)"
    case (false, true): return "Listening to: \(title)"
    case (false, false): return "Listening to: \(title) · \(count)"
    }
  }
  /// A failure ends the session, so it wins over a warning about a running one. Nothing is sent
  /// while paused, so a silence warning would mislead.
  var banner: CaptionFailure? { failure ?? (phase.isPaused ? nil : audioWarning) }
}

/// Reduces ordered UniFFI events into a bounded set of visible caption rows.
struct CaptionStore {
  private(set) var lines: [CaptionLine] = []
  private var newestSegment: UInt64?

  @discardableResult
  mutating func accept(_ event: DootCore.CaptionEvent) -> Bool {
    let segment: UInt64
    switch event {
    case .sourcePartial(let id, _, _), .sourceFinal(let id, _), .translation(let id, _, _, _, _):
      segment = id
    case .speaker(let id, let speaker):
      // A label only marks a shown line. It never makes a line, and it does not keep it alive.
      guard let index = lines.firstIndex(where: { $0.id == id }), lines[index].speaker != speaker else { return false }
      lines[index].speaker = speaker
      return true
    default: return false
    }
    var index = lines.firstIndex { $0.id == segment }
    if index == nil {
      // An empty source final has nothing to show. A translation final may still follow it.
      if case .sourceFinal(_, "") = event { return false }
      // Evicted or expired segments must never reappear after a late callback.
      if let newestSegment, segment <= newestSegment { return false }
      newestSegment = segment
      lines.append(CaptionLine(id: segment))
      if lines.count > 3 { lines.removeFirst(lines.count - 3) }
      index = lines.count - 1
    }
    guard let index else { return false }
    switch event {
    case .sourcePartial(_, let committed, let tentative):
      guard !lines[index].sourceFinal, !lines[index].translationFinal,
        committed.hasPrefix(lines[index].sourceCommitted) else { return false }
      lines[index].sourceCommitted = committed
      lines[index].sourceTentative = tentative
    case .sourceFinal(_, let text):
      guard !lines[index].sourceFinal, !lines[index].translationFinal else { return false }
      lines[index].sourceCommitted = text.isEmpty ? lines[index].sourceText : text
      lines[index].sourceTentative = ""
      lines[index].sourceFinal = true
    case .translation(_, let committed, let tentative, let status, let revision):
      guard !lines[index].translationFinal,
        lines[index].revision.map({ revision > $0 }) ?? true else { return false }
      guard status == .final || committed.hasPrefix(lines[index].committed) else { return false }
      lines[index].committed = committed
      lines[index].tentative = tentative
      lines[index].translationFinal = status == .final
      lines[index].revision = revision
    default: return false
    }
    lines[index].updatedAt = Date()
    lines[index].faded = false
    return true
  }

  /// Leaves pending translations visible for the engine's timeout, then retires stale text.
  mutating func expire(now: Date, translating: Bool, running: Bool) {
    for index in lines.indices {
      let settled = lines[index].translationFinal || (lines[index].sourceFinal && !translating) || !running
      let hold = settled ? 10.0 : 30.0
      lines[index].faded = now.timeIntervalSince(lines[index].updatedAt) >= hold
    }
    lines.removeAll {
      let settled = $0.translationFinal || ($0.sourceFinal && !translating) || !running
      return now.timeIntervalSince($0.updatedAt) >= (settled ? 11 : 31)
    }
  }
}
