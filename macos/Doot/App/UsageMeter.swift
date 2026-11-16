import Foundation

/// The session limit ("Pause after"). `baseline` is the sent time at the last start or resume,
/// so every resume grants a full new interval.
struct SessionLimit: Equatable {
  /// The choices in minutes. 0 is Off.
  static let choices = [0, 15, 30, 60, 120]
  private(set) var baseline = 0.0

  func reached(sent: Double, minutes: Int) -> Bool {
    minutes > 0 && sent - baseline >= Double(minutes) * 60
  }

  mutating func restart(at sent: Double) { baseline = sent }
}

/// Words for the usage figures.
enum UsageFormat {
  /// "12 min 05 s", or "45 s" under one minute.
  static func duration(_ seconds: Double) -> String {
    let total = Int(max(0, seconds.isFinite ? seconds : 0))
    return total < 60 ? "\(total) s" : String(format: "%d min %02d s", total / 60, total % 60)
  }
}
