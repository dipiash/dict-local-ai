import Foundation

public struct VoiceEnrollmentGate: Sendable {
  public struct Settings: Sendable, Equatable {
    public var minimumSpeechSeconds = 8.0
    public var hardFloorSpeechSeconds = 3.0
    public var minimumWindows = 3
    public var maximumWindows = 64
    public var windowSeconds = 2.0
    public var medoidMinimumCosine = 0.35
    public var minimumKeptSpeechShare = 0.85
    public var maximumClippedShare = 0.01
    public var maximumQuietShare = 0.5
    public init() {}

    var isValid: Bool {
      let seconds = [minimumSpeechSeconds, hardFloorSpeechSeconds]
      return seconds.allSatisfy {
        $0.isFinite && $0 > 0 && $0 <= VoiceEnrollmentGate.maximumSeconds
      }
        && hardFloorSpeechSeconds <= minimumSpeechSeconds
        && minimumWindows >= 2 && maximumWindows >= minimumWindows
        && windowSeconds.isFinite && windowSeconds > 0 && windowSeconds <= 60
        && medoidMinimumCosine.isFinite && (-1...1).contains(medoidMinimumCosine)
        && minimumKeptSpeechShare.isFinite && (0...1).contains(minimumKeptSpeechShare)
        && maximumClippedShare.isFinite && (0...1).contains(maximumClippedShare)
        && maximumQuietShare.isFinite && (0...1).contains(maximumQuietShare)
    }
  }

  public enum Refusal: String, Sendable, Equatable, CaseIterable {
    case invalidSettings = "invalid_settings"
    case invalidInput = "invalid_input"
    case modelMismatch = "model_mismatch"
    case dimensionMismatch = "dimension_mismatch"
    case invalidVector = "invalid_vector"
    case speechBelowHardFloor = "speech_below_hard_floor"
    case speechBelowMinimum = "speech_below_minimum"
    case tooFewWindows = "too_few_windows"
    case tooManyWindows = "too_many_windows"
    case severalVoices = "several_voices"
    case clipping
    case tooQuiet = "too_quiet"
  }

  public struct SpeechSegment: Sendable, Equatable {
    public let start: Double
    public let end: Double
    public init(start: Double, end: Double) {
      self.start = start
      self.end = end
    }
  }

  public struct SignalStats: Sendable, Equatable {
    public let clippedShare: Double
    public let quietShare: Double
    public init(clippedShare: Double, quietShare: Double) {
      self.clippedShare = clippedShare
      self.quietShare = quietShare
    }
  }

  public struct Candidate: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
  {
    public let modelID: String
    public let segments: [SpeechSegment]
    public let windowStarts: [Int]
    public let windowVectors: [[Float]]
    public let signal: SignalStats
    public init(
      modelID: String, segments: [SpeechSegment], windowStarts: [Int], windowVectors: [[Float]],
      signal: SignalStats
    ) {
      self.modelID = modelID
      self.segments = segments
      self.windowStarts = windowStarts
      self.windowVectors = windowVectors
      self.signal = signal
    }
    public var description: String {
      "VoiceEnrollmentGate.Candidate(segments=\(segments.count), windows=\(windowVectors.count))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
  }

  public struct Accepted: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
  {
    public let modelID: String
    public let vector: [Float]
    public let netSpeechSeconds: Double
    public let qualityFlags: Int
    fileprivate init(modelID: String, vector: [Float], netSpeechSeconds: Double) {
      self.modelID = modelID
      self.vector = vector
      self.netSpeechSeconds = netSpeechSeconds
      self.qualityFlags = 0
    }
    public var description: String {
      "VoiceEnrollmentGate.Accepted(speech_s=\(Int(netSpeechSeconds)))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
  }

  public enum Verdict: Sendable, CustomStringConvertible {
    case accepted(Accepted)
    case refused(Refusal)
    public var description: String {
      switch self {
      case .accepted(let sample): return sample.description
      case .refused(let code): return "refused(\(code.rawValue))"
      }
    }
  }

  public static let maximumSeconds = 86_400.0

  public let modelID: String
  public let dimension: Int
  public let settings: Settings
  private let onEvent: @Sendable (String, String) -> Void

  public init(
    modelID: String, dimension: Int, settings: Settings = .init(),
    onEvent: @escaping @Sendable (String, String) -> Void = { _, _ in }
  ) {
    self.modelID = modelID
    self.dimension = dimension
    self.settings = settings
    self.onEvent = onEvent
  }

  public func precheck(
    modelID candidateModelID: String, segments: [SpeechSegment], signal: SignalStats
  ) -> Refusal? {
    guard settings.isValid else { return .invalidSettings }
    guard (0...1).contains(signal.clippedShare), (0...1).contains(signal.quietShare),
      Self.netSpeechSeconds(segments) != nil
    else { return .invalidInput }
    guard candidateModelID == modelID else { return .modelMismatch }
    if let refusal = checkSpeech(segments) { return refusal }
    if signal.clippedShare > settings.maximumClippedShare { return .clipping }
    if signal.quietShare > settings.maximumQuietShare { return .tooQuiet }
    return nil
  }

  public func checkSpeech(_ segments: [SpeechSegment]) -> Refusal? {
    guard settings.isValid else { return .invalidSettings }
    guard let speech = Self.netSpeechSeconds(segments) else { return .invalidInput }
    if speech < settings.hardFloorSpeechSeconds { return .speechBelowHardFloor }
    if speech < settings.minimumSpeechSeconds { return .speechBelowMinimum }
    return nil
  }

  public func evaluate(_ candidate: Candidate) -> Verdict {
    report(decide(candidate))
  }

  public func evaluate(
    modelID candidateModelID: String, segments: [SpeechSegment], signal: SignalStats,
    windows: () throws -> (starts: [Int], vectors: [[Float]])
  ) rethrows -> Verdict {
    if let refusal = precheck(modelID: candidateModelID, segments: segments, signal: signal) {
      return report(.refused(refusal))
    }
    let cut = try windows()
    return evaluate(
      Candidate(
        modelID: candidateModelID, segments: segments, windowStarts: cut.starts,
        windowVectors: cut.vectors, signal: signal))
  }

  private func report(_ verdict: Verdict) -> Verdict {
    switch verdict {
    case .accepted: onEvent("voice_sample_gate_accepted", "")
    case .refused(let code): onEvent("voice_sample_gate_refused", "code=\(code.rawValue)")
    }
    return verdict
  }

  public static func netSpeechSeconds(_ segments: [SpeechSegment]) -> Double? {
    let valid = segments.allSatisfy {
      $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start
        && $0.end <= maximumSeconds
    }
    guard valid else { return nil }
    var total = 0.0
    var edge = -Double.infinity
    for segment in segments.sorted(by: { $0.start < $1.start }) {
      let from = max(segment.start, edge)
      if segment.end > from { total += segment.end - from }
      edge = max(edge, segment.end)
    }
    return total
  }

  private func decide(_ candidate: Candidate) -> Verdict {
    if let refusal = precheck(
      modelID: candidate.modelID, segments: candidate.segments, signal: candidate.signal)
    {
      return .refused(refusal)
    }
    guard let speech = Self.netSpeechSeconds(candidate.segments) else {
      return .refused(.invalidInput)
    }
    guard candidate.windowStarts.count == candidate.windowVectors.count,
      candidate.windowStarts.allSatisfy({ $0 >= 0 })
    else { return .refused(.invalidInput) }
    guard candidate.windowVectors.allSatisfy({ $0.count == dimension }) else {
      return .refused(.dimensionMismatch)
    }
    if candidate.windowVectors.count > settings.maximumWindows { return .refused(.tooManyWindows) }
    var units: [[Double]] = []
    for vector in candidate.windowVectors {
      guard let unit = Self.unit(vector) else { return .refused(.invalidVector) }
      units.append(unit)
    }
    if units.count < settings.minimumWindows { return .refused(.tooFewWindows) }
    var medoidIndex = 0
    var best = -Double.infinity
    for i in units.indices {
      var total = 0.0
      for j in units.indices { total += Self.dot(units[i], units[j]) }
      if total > best {
        best = total
        medoidIndex = i
      }
    }
    let kept = units.indices.filter {
      Self.dot(units[medoidIndex], units[$0]) >= settings.medoidMinimumCosine
    }
    let geometry = VoiceSampleAudio.SpeechGeometry(
      segments: candidate.segments, windowSamples: windowSamples)
    let all = geometry.speechFrames(inWindowsAt: candidate.windowStarts)
    let retainedSpeechShare =
      all == 0
      ? 0
      : Double(geometry.speechFrames(inWindowsAt: kept.map { candidate.windowStarts[$0] }))
        / Double(all)
    if retainedSpeechShare < settings.minimumKeptSpeechShare { return .refused(.severalVoices) }
    var mean = [Double](repeating: 0, count: dimension)
    for index in kept { for i in 0..<dimension { mean[i] += units[index][i] } }
    guard let center = Self.unit(mean.map(Float.init)) else { return .refused(.severalVoices) }
    return .accepted(
      Accepted(modelID: modelID, vector: center.map(Float.init), netSpeechSeconds: speech))
  }

  public var windowSamples: Int { VoiceSampleAudio.samples(seconds: settings.windowSeconds) }

  public func windowStarts(sampleCount: Int, segments: [SpeechSegment]) -> [Int] {
    VoiceSampleAudio.windowStarts(
      sampleCount: sampleCount, segments: segments, windowSamples: windowSamples)
  }

  private static func unit(_ vector: [Float]) -> [Double]? {
    guard vector.allSatisfy(\.isFinite) else { return nil }
    let values = vector.map(Double.init)
    let norm = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
    guard norm > 1e-6 else { return nil }
    return values.map { $0 / norm }
  }

  private static func dot(_ a: [Double], _ b: [Double]) -> Double {
    var sum = 0.0
    for i in a.indices { sum += a[i] * b[i] }
    return sum
  }
}

public struct VoiceSampleSetPolicy: Sendable, Equatable {
  public var minimumSamples = 3
  public var minimumTotalSpeechSeconds = 20.0
  public var minimumSampleSpeechSeconds = 8.0
  public init() {}
  public init(gateSettings: VoiceEnrollmentGate.Settings) {
    minimumSampleSpeechSeconds = gateSettings.minimumSpeechSeconds
  }

  public enum Readiness: Sendable, Equatable {
    case ready
    case needsMore(samples: Int, speechSeconds: Double)
    case invalidPolicy
  }

  public func readiness(sampleSpeechSeconds: [Double]) -> Readiness {
    guard minimumSamples > 0, minimumTotalSpeechSeconds.isFinite, minimumTotalSpeechSeconds > 0,
      minimumSampleSpeechSeconds.isFinite, minimumSampleSpeechSeconds > 0
    else { return .invalidPolicy }
    let valid = sampleSpeechSeconds.filter {
      $0.isFinite && $0 >= minimumSampleSpeechSeconds && $0 <= VoiceEnrollmentGate.maximumSeconds
    }
    let samples = max(0, minimumSamples - valid.count)
    let seconds = max(0, minimumTotalSpeechSeconds - valid.reduce(0, +))
    if samples == 0 && seconds == 0 { return .ready }
    return .needsMore(samples: samples, speechSeconds: seconds)
  }
}
