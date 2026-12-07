import Foundation

public enum LivePreviewText {
  public static let limit = 160

  public static func tail(of text: String, limit: Int = LivePreviewText.limit) -> String {
    let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.count > limit else { return value }
    let cut = value.index(value.endIndex, offsetBy: -limit)
    var rest = value[cut...]
    if !value[value.index(before: cut)].isWhitespace,
      let space = rest.firstIndex(where: \.isWhitespace)
    {
      let words = rest[rest.index(after: space)...]
      if !words.isEmpty { rest = words }
    }
    return "…" + rest.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

public struct LivePreviewState: Sendable {
  public private(set) var text = ""
  private var epoch = 0
  private var textGeneration = 0
  private var deliveredWindows = 0
  private var cadence = LivePreviewCadence()

  public init() {}

  public mutating func request(at now: TimeInterval) -> Int? {
    cadence.due(at: now) ? epoch : nil
  }

  @discardableResult
  public mutating func deliver(_ value: String, token: Int, generation: Int = 0) -> Bool {
    guard token == epoch, generation >= deliveredWindows else { return false }
    text = value
    textGeneration = generation
    return true
  }

  public mutating func windowDelivered(count: Int) {
    deliveredWindows = max(deliveredWindows, count)
    if textGeneration < count { text = "" }
  }

  public mutating func clear() {
    text = ""
    epoch += 1
  }
}

public struct LivePreviewCadence: Sendable {
  public static let interval: TimeInterval = 1
  private var last: TimeInterval?

  public init() {}

  public mutating func due(at now: TimeInterval) -> Bool {
    if let last, now - last < Self.interval { return false }
    last = now
    return true
  }
}

public struct LatencySummary: Equatable, Sendable {
  public let median: Double
  public let minimum: Double
  public let maximum: Double
  public let mean: Double
  public let standardDeviation: Double

  public init?(_ values: [Double]) {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    median = sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    minimum = sorted[0]
    maximum = sorted[sorted.count - 1]
    let average = values.reduce(0, +) / Double(values.count)
    mean = average
    let squares = values.reduce(0) { $0 + ($1 - average) * ($1 - average) }
    standardDeviation = values.count > 1 ? (squares / Double(values.count - 1)).squareRoot() : 0
  }
}

public enum LivePreviewDefault {
  public static let allowedSlowdown = 1.05
  public static let allowedGrowth = 0.05

  public struct Comparison: Sendable {
    public var medianWithout: Double
    public var medianWith: Double
    public var lagWithout: Double
    public var lagWith: Double
    public var lagSpread: Double

    public init(
      medianWithout: Double, medianWith: Double, lagWithout: Double, lagWith: Double,
      lagSpread: Double
    ) {
      self.medianWithout = medianWithout
      self.medianWith = medianWith
      self.lagWithout = lagWithout
      self.lagWith = lagWith
      self.lagSpread = lagSpread
    }

    public var isAcceptable: Bool {
      medianWithout > 0 && medianWith / medianWithout <= LivePreviewDefault.allowedSlowdown
        && lagWith <= lagWithout + lagSpread
    }
  }

  public enum Verdict: String, Sendable {
    case on, off
    case measurementInvalid = "measurement_invalid"
    case insufficientData = "insufficient_data"
  }

  public static func verdict(
    short: Comparison?, long: Comparison?, growthWithout: Double?, growthWith: Double?,
    textsIdentical: Bool, windowCountsMatch: Bool
  ) -> Verdict {
    guard textsIdentical, windowCountsMatch else { return .measurementInvalid }
    guard let short, let long, let growthWithout, let growthWith else { return .insufficientData }
    let steady = growthWith <= max(growthWithout, 0) + allowedGrowth
    return short.isAcceptable && long.isAcceptable && steady ? .on : .off
  }
}

public enum LagTrend {
  public static func growth(of lags: [Double]) -> Double? {
    guard lags.count >= 3 else { return nil }
    let third = lags.count / 3
    func mean(_ values: ArraySlice<Double>) -> Double { values.reduce(0, +) / Double(values.count) }
    return mean(lags.suffix(third)) - mean(lags.prefix(third))
  }
}
