public struct WatchdogHeartbeat: Sendable {
  private var lastHeartbeat: Double
  private var lastPoll: Double
  private var reported = false
  private var suspended = false

  public init(now: Double) {
    lastHeartbeat = now
    lastPoll = now
  }

  public mutating func beat(now: Double) {
    lastHeartbeat = now
    reported = false
  }

  public mutating func setSuspended(_ value: Bool, now: Double) {
    suspended = value
    lastPoll = now
    beat(now: now)
  }

  public mutating func poll(now: Double) -> Double? {
    defer { lastPoll = now }
    guard !suspended else { return nil }
    if now < lastPoll || now - lastPoll > 10 {
      beat(now: now)
      return nil
    }
    let lag = now - lastHeartbeat
    guard lag > 10, !reported else { return nil }
    reported = true
    return lag
  }
}
