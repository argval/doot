import DootCore
import Foundation

/// One state for everything the app can run. `demo` plays scripted sample captions: no engine,
/// no audio capture, no History. `isActive` is true for a real capture only.
/// Moves: idle or failed → starting → capturing ⇄ paused → stopping → idle; starting or
/// capturing → failed; idle → demo → idle. Stop works from starting, capturing, and paused.
enum CapturePhase: String {
  case idle, starting, capturing, paused, stopping, failed
  case demo = "sample captions"
  var isActive: Bool { self == .starting || self == .capturing || self == .paused || self == .stopping }
  /// A real capture or the sample captions run, so the capture control means "stop".
  var isRunning: Bool { isActive || self == .demo }
}

/// What the user can do about a failure. The UI shows a matching button.
enum FailureRecovery: Equatable {
  case audioPermissions, retry
}

struct CaptionFailure: Equatable {
  let message: String
  var recovery: FailureRecovery?
}

/// Keeps source and translation tracks separate so a source final cannot seal a translation early.
struct CaptionLine: Identifiable, Equatable {
  let id: UInt64
  var sourceText = ""
  var committed = ""
  var tentative = ""
  var sourceFinal = false
  var translationFinal = false
  var revision: UInt32?
  var updatedAt = Date()
  var faded = false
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
  /// A failure ends the session, so it wins over a warning about a running one. Nothing is sent
  /// while paused, so a silence warning would mislead.
  var banner: CaptionFailure? { failure ?? (phase == .paused ? nil : audioWarning) }
}

/// Reduces ordered UniFFI events into a bounded set of visible caption rows.
struct CaptionStore {
  private(set) var lines: [CaptionLine] = []
  private var newestSegment: UInt64?

  @discardableResult
  mutating func accept(_ event: DootCore.CaptionEvent) -> Bool {
    let segment: UInt64
    switch event {
    case .sourcePartial(let id, _), .sourceFinal(let id, _), .translation(let id, _, _, _, _):
      segment = id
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
    case .sourcePartial(_, let text):
      guard !lines[index].sourceFinal, !lines[index].translationFinal else { return false }
      lines[index].sourceText = text
    case .sourceFinal(_, let text):
      guard !lines[index].sourceFinal, !lines[index].translationFinal else { return false }
      if !text.isEmpty { lines[index].sourceText = text }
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
