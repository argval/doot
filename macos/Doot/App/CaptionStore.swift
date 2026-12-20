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
/// Source committed text only grows until final; a tentative translation can change in full until
/// it settles as final or unavailable.
struct CaptionLine: Identifiable, Equatable {
  enum SourceState: Equatable {
    case live(committed: String, tentative: String)
    case final(String)
  }

  enum TranslationState: Equatable {
    case none
    case tentative(committed: String, tentative: String, revision: UInt32)
    case final(text: String, revision: UInt32)
    case unavailable(revision: UInt32)

    var revision: UInt32? {
      switch self {
      case .none: nil
      case .tentative(_, _, let revision), .final(_, let revision), .unavailable(let revision): revision
      }
    }

    var isSettled: Bool {
      switch self {
      case .final, .unavailable: true
      case .none, .tentative: false
      }
    }
  }

  let id: UInt64
  var source: SourceState = .live(committed: "", tentative: "")
  var translation: TranslationState = .none
  var updatedAt = Date()
  var faded = false
  /// Who spoke a finished line, counted from 1. `nil` until the core labels it.
  var speaker: UInt8?

  var sourceCommitted: String {
    switch source {
    case .live(let committed, _): committed
    case .final(let text): text
    }
  }

  var sourceTentative: String {
    switch source {
    case .live(_, let tentative): tentative
    case .final: ""
    }
  }

  var committed: String {
    switch translation {
    case .tentative(let committed, _, _): committed
    case .final(let text, _): text
    case .none, .unavailable: ""
    }
  }

  var tentative: String {
    switch translation {
    case .tentative(_, let tentative, _): tentative
    case .none, .final, .unavailable: ""
    }
  }

  var sourceFinal: Bool {
    if case .final = source { true } else { false }
  }

  var translationFinal: Bool {
    if case .final = translation { true } else { false }
  }

  var revision: UInt32? { translation.revision }
  var sourceText: String { sourceCommitted + sourceTentative }
  var hasTranslation: Bool { !committed.isEmpty || !tentative.isEmpty }
  var text: String { hasTranslation ? committed + tentative : sourceText }
  var isLive: Bool { !(translation.isSettled || (sourceFinal && !hasTranslation)) }

  /// True when the line is done waiting for further text updates and can expire on the normal timer.
  func isSettled(translating: Bool, running: Bool) -> Bool {
    translation.isSettled || (sourceFinal && !translating) || !running
  }

  /// Applies one text event for this segment and rejects invalid or stale transitions.
  mutating func apply(_ event: DootCore.CaptionEvent) -> Bool {
    switch event {
    case .sourcePartial(_, let committed, let tentative):
      guard case .live(let currentCommitted, _) = source,
        !translation.isSettled,
        !committed.isEmpty || !tentative.isEmpty,
        committed.hasPrefix(currentCommitted)
      else { return false }
      source = .live(committed: committed, tentative: tentative)
      return true
    case .sourceFinal(_, let text):
      guard case .live = source, !translation.isSettled else { return false }
      source = .final(text.isEmpty ? sourceText : text)
      return true
    case .translation(_, let committed, let tentative, let status, let revision):
      guard !translation.isSettled,
        translation.revision.map({ revision > $0 }) ?? true
      else { return false }
      switch status {
      case .tentative:
        guard !committed.isEmpty || !tentative.isEmpty else { return false }
        translation = .tentative(committed: committed, tentative: tentative, revision: revision)
      case .final:
        let text = committed + tentative
        guard !text.isEmpty else { return false }
        translation = .final(text: text, revision: revision)
      case .unavailable:
        translation = .unavailable(revision: revision)
      }
      return true
    default:
      return false
    }
  }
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
    if let index = lines.firstIndex(where: { $0.id == segment }) {
      guard lines[index].apply(event) else { return false }
      if lines[index].text.isEmpty {
        lines.remove(at: index)
        return true
      }
      lines[index].updatedAt = Date()
      lines[index].faded = false
      return true
    }
    // Evicted or expired segments must never reappear after a late callback.
    if let newestSegment, segment <= newestSegment { return false }
    // An empty source final, unavailable translation, or empty draft has nothing to show.
    var line = CaptionLine(id: segment)
    guard line.apply(event), !line.text.isEmpty else { return false }
    newestSegment = segment
    line.updatedAt = Date()
    line.faded = false
    lines.append(line)
    if lines.count > 3 { lines.removeFirst(lines.count - 3) }
    return true
  }

  /// Leaves pending translations visible for the engine's timeout, then retires stale text.
  mutating func expire(now: Date, translating: Bool, running: Bool) {
    for index in lines.indices {
      let hold = lines[index].isSettled(translating: translating, running: running) ? 10.0 : 30.0
      lines[index].faded = now.timeIntervalSince(lines[index].updatedAt) >= hold
    }
    lines.removeAll {
      let remove = $0.isSettled(translating: translating, running: running) ? 11.0 : 31.0
      return now.timeIntervalSince($0.updatedAt) >= remove
    }
  }
}
