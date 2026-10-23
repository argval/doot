import Foundation

/// Decides when the capture loop restarts the tap or gives up. It is pure: the caller passes the
/// clock and the callback counter, so tests need no audio hardware. After `.restart` the caller
/// must report the outcome with `restarted` or `restartFailed`.
struct CaptureSupervisor {
  struct Limits {
    /// Seconds without an IOProc callback before capture counts as stalled.
    var stall: TimeInterval = 5
    /// Restarts allowed inside `restartWindow` before the session fails.
    var maxRestarts = 3
    var restartWindow: TimeInterval = 60
    /// Pause between attempts while no device or tap can be created.
    var retryInterval: TimeInterval = 1
    /// How long attempts continue before the session fails.
    var deviceWait: TimeInterval = 30
  }

  enum Reason: Equatable { case routeChanged, stalled, retry }
  enum Action: Equatable {
    case none
    case restart(Reason)
    case fail(String)
  }

  private let limits: Limits
  private var lastCount: UInt64
  private var lastCallback: Date
  private var restarts: [Date] = []
  private var recoveringSince: Date?
  private var nextAttempt = Date.distantPast

  var isRecovering: Bool { recoveringSince != nil }

  init(now: Date, callbacks: UInt64, limits: Limits = Limits()) {
    self.limits = limits
    lastCount = callbacks
    lastCallback = now
  }

  /// Call every loop pass. `routeChanged` is true when the output device or tap format changed.
  mutating func tick(now: Date, callbacks: UInt64, routeChanged: Bool) -> Action {
    if recoveringSince != nil {
      guard now >= nextAttempt else { return .none }
      nextAttempt = now.addingTimeInterval(limits.retryInterval)
      return .restart(.retry)
    }
    if callbacks != lastCount {
      lastCount = callbacks
      lastCallback = now
    }
    let reason: Reason
    if routeChanged {
      reason = .routeChanged
    } else if now.timeIntervalSince(lastCallback) > limits.stall {
      reason = .stalled
    } else {
      return .none
    }
    // A local copy: the closure must not read `self` while `restarts` is being mutated.
    let window = limits.restartWindow
    restarts.removeAll { now.timeIntervalSince($0) > window }
    guard restarts.count < limits.maxRestarts else {
      return .fail(
        "System audio capture restarted \(limits.maxRestarts) times in \(Int(limits.restartWindow)) seconds. Check the output device and Doot's audio access in Privacy & Security, then start again."
      )
    }
    restarts.append(now)
    recoveringSince = now
    nextAttempt = now.addingTimeInterval(limits.retryInterval)
    return .restart(reason)
  }

  /// The restarted tap is running; start counting callbacks again.
  mutating func restarted(now: Date, callbacks: UInt64) {
    recoveringSince = nil
    lastCount = callbacks
    lastCallback = now
  }

  /// The restart failed. Retries continue until `deviceWait` has passed since recovery began.
  mutating func restartFailed(now: Date, error: String) -> Action {
    guard let since = recoveringSince, now.timeIntervalSince(since) < limits.deviceWait else {
      return .fail(
        "System audio capture could not restart for \(Int(limits.deviceWait)) seconds. \(error) Connect an audio output device or check Doot's audio access, then start again."
      )
    }
    return .none
  }
}

/// Tells digital silence from quiet audio. Core Audio delivers exact zeros when nothing plays,
/// and macOS may also deliver zeros when access is denied instead of returning an error. So zeros
/// are ambiguous, but any non-zero sample proves that access works.
struct AudioActivity {
  private(set) var receivedSignal = false
  private(set) var receivedAudible = false

  /// Returns true the first time a non-zero sample arrives.
  @discardableResult
  mutating func observe(_ samples: ArraySlice<Float>) -> Bool {
    var peak: Float = 0
    for sample in samples { peak = max(peak, abs(sample)) }
    let first = !receivedSignal && peak > 0
    if peak > 0 { receivedSignal = true }
    // 0.01 is about -40 dBFS, the same onset level the delay measurement uses.
    if peak >= 0.01 { receivedAudible = true }
    return first
  }
}
