import Foundation

/// Keeps a running total of sent audio per calendar month in `UserDefaults`. The date and the
/// defaults are injected, so tests use a throwaway suite and a fixed date.
struct UsageLedger {
  let defaults: UserDefaults
  var now: () -> Date = Date.init
  var calendar = Calendar(identifier: .gregorian)

  /// One key per year and month, for example `usage.sentSeconds.2026-11`.
  func key(for date: Date) -> String {
    let parts = calendar.dateComponents([.year, .month], from: date)
    return String(format: "usage.sentSeconds.%04d-%02d", parts.year ?? 0, parts.month ?? 0)
  }

  /// Seconds sent in the current month. A new month starts at 0 because its key is new.
  var monthSeconds: Double { defaults.double(forKey: key(for: now())) }

  /// Adds sent audio to the current month. Ignores zero, negative, and non-finite values.
  func add(_ seconds: Double) {
    guard seconds.isFinite, seconds > 0 else { return }
    defaults.set(monthSeconds + seconds, forKey: key(for: now()))
  }
}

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

  /// The estimate is minutes sent times the price the user typed. The unit is the user's own.
  static func estimate(seconds: Double, costPerMinute: Double?) -> String? {
    guard let costPerMinute, seconds.isFinite else { return nil }
    return String(format: "%.2f", max(0, seconds) / 60 * costPerMinute)
  }
}
