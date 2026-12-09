public struct PermissionRefreshPolicy: Sendable {
  public static let stableInterval: Double = 60
  public static let recoveryInterval: Double = 5
  private var lastProbe: Double?

  public init() {}

  public mutating func shouldProbe(now: Double, force: Bool, stable: Bool) -> Bool {
    let interval = stable ? Self.stableInterval : Self.recoveryInterval
    if !force, let lastProbe, now >= lastProbe, now - lastProbe < interval { return false }
    lastProbe = now
    return true
  }
}
