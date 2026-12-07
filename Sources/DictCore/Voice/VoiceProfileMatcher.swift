import Foundation

public struct VoiceProfileMatcher: Sendable {
  public struct Settings: Sendable, Equatable {
    public var threshold = 0.60
    public var margin = 0.05
    public var minimumTurnSeconds = 1.0
    public var leaderShare = 0.6
    public var leaderTolerance = 0.1
    public init() {}
  }

  public struct Profile: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
  {
    public let label: String
    public let vectors: [[Float]]
    public init(label: String, vectors: [[Float]]) {
      self.label = label
      self.vectors = vectors
    }
    public var description: String { "VoiceProfileMatcher.Profile(vectors=\(vectors.count))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
  }

  public enum Verdict: String, Sendable, Equatable {
    case match
    case unknown
  }

  public struct Decision: Sendable, Equatable {
    public let candidate: String?
    public let similarity: Double
    public let margin: Double?
    public let verdict: Verdict
  }

  public struct Turn: Sendable {
    public let id: Int
    public let speaker: String
    public let seconds: Double
    public let vector: [Float]?
    public init(id: Int, speaker: String, seconds: Double, vector: [Float]?) {
      self.id = id
      self.speaker = speaker
      self.seconds = seconds
      self.vector = vector
    }
  }

  public struct ReplyMatch: Sendable, Equatable {
    public let id: Int
    public let speaker: String
    public let own: Decision
    public let candidate: String?
    public let overridesSpeaker: Bool
  }

  public struct Outcome: Sendable, Equatable {
    public let speakers: [(speaker: String, decision: Decision)]
    public let replies: [ReplyMatch]
    public init(speakers: [(speaker: String, decision: Decision)], replies: [ReplyMatch]) {
      self.speakers = speakers
      self.replies = replies
    }
    public static func == (lhs: Outcome, rhs: Outcome) -> Bool {
      lhs.replies == rhs.replies && lhs.speakers.count == rhs.speakers.count
        && zip(lhs.speakers, rhs.speakers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
  }

  public enum SetupError: Error, Equatable {
    case noProfiles
    case duplicateLabel
    case invalidVector
    case dimensionMismatch
  }

  public let settings: Settings
  public let dimension: Int
  private let people: [(label: String, units: [[Double]])]

  public init(profiles: [Profile], settings: Settings = .init()) throws {
    guard let first = profiles.first?.vectors.first else { throw SetupError.noProfiles }
    guard Set(profiles.map(\.label)).count == profiles.count else {
      throw SetupError.duplicateLabel
    }
    var people: [(label: String, units: [[Double]])] = []
    for profile in profiles.sorted(by: { $0.label < $1.label }) {
      guard !profile.vectors.isEmpty else { throw SetupError.noProfiles }
      var units: [[Double]] = []
      for vector in profile.vectors {
        guard vector.count == first.count else { throw SetupError.dimensionMismatch }
        guard let unit = Self.unit(vector) else { throw SetupError.invalidVector }
        units.append(unit)
      }
      people.append((profile.label, units))
    }
    self.people = people
    self.settings = settings
    dimension = first.count
  }

  private func scores(_ vector: [Float]?) -> [(label: String, score: Double)]? {
    guard let vector, vector.count == dimension, let unit = Self.unit(vector) else { return nil }
    return people.map { person in
      (label: person.label, score: person.units.map { Self.dot($0, unit) }.max() ?? -1)
    }
  }

  public func decide(_ vector: [Float]?) -> Decision {
    guard let scores = scores(vector) else {
      return Decision(candidate: nil, similarity: 0, margin: nil, verdict: .unknown)
    }
    var bestIndex = 0
    for index in scores.indices where scores[index].score > scores[bestIndex].score {
      bestIndex = index
    }
    let best = scores[bestIndex]
    let others = scores.indices.filter { $0 != bestIndex }.map { scores[$0].score }
    let second = others.max()
    let margin = second.map { best.score - $0 }
    let sure = best.score >= settings.threshold && (margin ?? .infinity) >= settings.margin
    return Decision(
      candidate: best.label, similarity: best.score, margin: margin,
      verdict: sure ? .match : .unknown)
  }

  public func match(turns: [Turn]) -> Outcome {
    let own = turns.map {
      $0.seconds >= settings.minimumTurnSeconds ? decide($0.vector) : decide(nil)
    }
    var bySpeaker: [String: [Int]] = [:]
    for (index, turn) in turns.enumerated() { bySpeaker[turn.speaker, default: []].append(index) }
    var speakers: [(speaker: String, decision: Decision)] = []
    for speaker in bySpeaker.keys.sorted() {
      speakers.append((speaker, vote(indexes: bySpeaker[speaker] ?? [], turns: turns, own: own)))
    }
    let speakerDecision = Dictionary(
      uniqueKeysWithValues: speakers.map { ($0.speaker, $0.decision) })
    var replies: [ReplyMatch] = []
    for (index, turn) in turns.enumerated() {
      let overall = speakerDecision[turn.speaker]
      let speakerPerson = overall?.verdict == .match ? overall?.candidate : nil
      var candidate = own[index].verdict == .match ? own[index].candidate : nil
      if turn.seconds < settings.minimumTurnSeconds {
        candidate = nil
      } else if let leader = speakerPerson, closeToLeader(turn.vector, leader, own[index]) {
        candidate = leader
      }
      replies.append(
        ReplyMatch(
          id: turn.id, speaker: turn.speaker, own: own[index], candidate: candidate,
          overridesSpeaker: candidate != speakerPerson))
    }
    return Outcome(speakers: speakers, replies: replies)
  }

  private func closeToLeader(_ vector: [Float]?, _ leader: String, _ own: Decision) -> Bool {
    guard people.count >= 2,
      let leaderScore = scores(vector)?.first(where: { $0.label == leader })?.score
    else { return false }
    guard leaderScore >= settings.threshold - settings.leaderTolerance else { return false }
    return own.candidate == leader || own.similarity - leaderScore < settings.margin
  }

  private func vote(indexes: [Int], turns: [Turn], own: [Decision]) -> Decision {
    var total = 0.0
    var weights: [String: Double] = [:]
    for index in indexes {
      let weight = turns[index].seconds * max(own[index].similarity, 0)
      total += weight
      if own[index].verdict == .match, let person = own[index].candidate {
        weights[person, default: 0] += weight
      }
    }
    guard let leader = weights.min(by: { ($1.value, $0.key) < ($0.value, $1.key) })?.key,
      let leaderWeight = weights[leader]
    else { return Decision(candidate: nil, similarity: 0, margin: nil, verdict: .unknown) }
    let leading = indexes.filter { own[$0].verdict == .match && own[$0].candidate == leader }
    let seconds = leading.reduce(0) { $0 + turns[$1].seconds }
    let similarity = leading.reduce(0) { $0 + turns[$1].seconds * own[$1].similarity } / seconds
    let margins = leading.compactMap { index in own[index].margin.map { (turns[index].seconds, $0) }
    }
    let marginSeconds = margins.reduce(0) { $0 + $1.0 }
    let margin = margins.isEmpty ? nil : margins.reduce(0) { $0 + $1.0 * $1.1 } / marginSeconds
    return Decision(
      candidate: leader, similarity: similarity, margin: margin,
      verdict: leaderWeight >= settings.leaderShare * total ? .match : .unknown)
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
