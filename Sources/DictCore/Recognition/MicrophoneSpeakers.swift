import Foundation

public enum MicrophoneSpeakers {
  public static let slotPrefix = "mic-"
  public static let minimumClusterSeconds = 3.0

  public static func slotID(_ number: Int) -> String { slotPrefix + String(number) }

  public static func isMicrophoneSlot(_ id: String?) -> Bool {
    guard let id else { return false }
    return id == OwnVoice.speakerID || id == OwnVoice.provisionalID || id.hasPrefix(slotPrefix)
  }

  public static func isMicrophone(_ slot: String?, in segments: [TranscriptSegment]) -> Bool {
    guard let slot else { return false }
    let slotSegments = segments.filter { $0.speakerID == slot }
    if slotSegments.isEmpty { return isMicrophoneSlot(slot) }
    if slotSegments.allSatisfy({ $0.channel == nil }) { return isMicrophoneSlot(slot) }
    return slotSegments.contains { $0.channel == OwnVoice.channel }
  }

  public static func track<T>(
    of slot: String, in segments: [TranscriptSegment], main: T?, microphone: T?,
    isDictation: Bool
  ) -> T? {
    guard isMicrophone(slot, in: segments) else { return main }
    if let microphone { return microphone }
    return isDictation ? main : nil
  }

  public struct Final: Sendable {
    public typealias Similarity = @Sendable ([TranscriptSegment]) async -> [String: Double]
    public let segments: [TranscriptSegment]
    public let similarity: Similarity
    public let hasOwnerSample: Bool
    public init(
      segments: [TranscriptSegment], hasOwnerSample: Bool = true,
      similarity: @escaping Similarity
    ) {
      self.segments = segments
      self.hasOwnerSample = hasOwnerSample
      self.similarity = similarity
    }
    public init(
      segments: [TranscriptSegment], ownerSimilarity: [String: Double], hasOwnerSample: Bool = true
    ) {
      self.init(
        segments: segments, hasOwnerSample: hasOwnerSample, similarity: { _ in ownerSimilarity })
    }
  }

  public static let comparisonSeconds = 6.0

  static func pieces(of segments: [TranscriptSegment]) -> [(
    speaker: String, parts: [TranscriptSegment]
  )] {
    var result: [(speaker: String, parts: [TranscriptSegment])] = []
    for speaker in clusters(of: segments) {
      var pieces: [[TranscriptSegment]] = []
      var current: [TranscriptSegment] = []
      var seconds = 0.0
      for part in segments.filter({ $0.speakerID == speaker }).sorted(by: { $0.start < $1.start }) {
        current.append(part)
        seconds += part.end - part.start
        if seconds >= comparisonSeconds {
          pieces.append(current)
          current = []
          seconds = 0
        }
      }
      if !current.isEmpty {
        if seconds < comparisonSeconds / 2, !pieces.isEmpty {
          pieces[pieces.count - 1] += current
        } else {
          pieces.append(current)
        }
      }
      result += pieces.map { (speaker, $0) }
    }
    return result
  }

  public static func ownerSimilarity(
    segments: [TranscriptSegment], matcher: VoiceProfileMatcher,
    vectorOf: ([TranscriptSegment]) throws -> [Float]?
  ) rethrows -> [String: Double] {
    var turns: [VoiceProfileMatcher.Turn] = []
    let eligible = eligibleClusters(of: segments)
    for (index, piece) in pieces(of: segments).filter({ eligible.contains($0.speaker) })
      .enumerated()
    {
      let seconds = piece.parts.reduce(0) { $0 + $1.end - $1.start }
      let vector = seconds >= matcher.settings.minimumTurnSeconds ? try vectorOf(piece.parts) : nil
      turns.append(.init(id: index, speaker: piece.speaker, seconds: seconds, vector: vector))
    }
    var result: [String: Double] = [:]
    for (speaker, decision) in matcher.match(turns: turns).speakers
    where decision.verdict == .match {
      result[speaker] = decision.similarity
    }
    return result
  }

  public static func owner(among similarity: [String: Double], clusters: [String]) -> String? {
    var chosen: String?
    for id in clusters {
      guard let value = similarity[id] else { continue }
      if chosen == nil || value > (similarity[chosen!] ?? -1) { chosen = id }
    }
    return chosen
  }

  public static func matchingOwnerCluster(
    segments: [TranscriptSegment], matcher: VoiceProfileMatcher,
    vectorOf: ([TranscriptSegment]) throws -> [Float]?
  ) rethrows -> String? {
    let similarity = try ownerSimilarity(segments: segments, matcher: matcher, vectorOf: vectorOf)
    let eligible = eligibleClusters(of: segments)
    return owner(among: similarity, clusters: clusters(of: segments).filter(eligible.contains))
  }

  public static func loneCluster(of segments: [TranscriptSegment]) -> String? {
    let eligible = eligibleClusters(of: segments)
    let clusters = clusters(of: segments).filter(eligible.contains)
    return clusters.count == 1 ? clusters[0] : nil
  }

  public static func clusters(of segments: [TranscriptSegment]) -> [String] {
    var seen: [String] = []
    for segment in segments.sorted(by: { $0.start < $1.start }) {
      if let id = segment.speakerID, !seen.contains(id) { seen.append(id) }
    }
    return seen
  }

  public static func eligibleClusters(of segments: [TranscriptSegment]) -> Set<String> {
    var seconds: [String: Double] = [:]
    for segment in segments {
      if let id = segment.speakerID { seconds[id, default: 0] += segment.end - segment.start }
    }
    return Set(seconds.filter { $0.value >= minimumClusterSeconds }.keys)
  }

  public static func names(
    of segments: [TranscriptSegment], ownerSimilarity: [String: Double], hasOwnerSample: Bool
  ) -> [String: String] {
    let eligible = eligibleClusters(of: segments)
    let clusters = clusters(of: segments).filter(eligible.contains)
    let me =
      hasOwnerSample
      ? owner(among: ownerSimilarity, clusters: clusters)
      : (clusters.count == 1 ? clusters[0] : nil)
    var names: [String: String] = [:]
    var next = 1
    for id in clusters {
      if id == me {
        names[id] = OwnVoice.speakerID
      } else {
        names[id] = slotID(next)
        next += 1
      }
    }
    return names
  }

  public static func assign(
    _ segments: [TranscriptSegment], ownerSimilarity: [String: Double], hasOwnerSample: Bool
  ) -> [TranscriptSegment] {
    let names = names(
      of: segments, ownerSimilarity: ownerSimilarity, hasOwnerSample: hasOwnerSample)
    let ownerAlone = names.count == 1 && names.values.first == OwnVoice.speakerID
    return segments.map { segment in
      guard let id = segment.speakerID else {
        return ownerAlone ? relabeled(segment, OwnVoice.speakerID) : segment
      }
      return relabeled(segment, names[id])
    }
  }

  public struct Summary: Encodable, Equatable, Sendable {
    public struct Cluster: Encodable, Equatable, Sendable {
      public let cluster: String
      public let assigned: String
      public let rawSeconds: Double
      public let keptSeconds: Double
      public let shareOfKept: Double
      public let ownerSimilarity: Double?
    }
    public let clusters: [Cluster]
    public let rawSeconds: Double
    public let echoSeconds: Double
    public let echoShare: Double
    public let keptSeconds: Double
    public let meSeconds: Double
    public let secondsLeftMe: Double
  }

  public static func summary(
    of final: Final, ownerSimilarity: [String: Double], system: [TranscriptSegment]
  ) -> Summary {
    func seconds(_ items: [TranscriptSegment], _ cluster: String? = nil) -> Double {
      items.filter { cluster == nil || $0.speakerID == cluster }.reduce(0) {
        $0 + $1.end - $1.start
      }
    }
    let reference = EchoFilter.Reference(system)
    let kept = final.segments.flatMap { EchoFilter.remaining(of: $0, in: reference) }
    let names = names(
      of: kept, ownerSimilarity: ownerSimilarity, hasOwnerSample: final.hasOwnerSample)
    let total = seconds(kept)
    let raw = seconds(final.segments)
    let clusters = clusters(of: final.segments).map { id in
      Summary.Cluster(
        cluster: id, assigned: names[id] ?? (seconds(kept, id) > 0 ? "none" : "echo"),
        rawSeconds: seconds(final.segments, id), keptSeconds: seconds(kept, id),
        shareOfKept: total > 0 ? seconds(kept, id) / total : 0,
        ownerSimilarity: ownerSimilarity[id])
    }
    let slotSegments = assign(
      kept, ownerSimilarity: ownerSimilarity, hasOwnerSample: final.hasOwnerSample
    )
    .filter { $0.speakerID == OwnVoice.speakerID }
    return Summary(
      clusters: clusters, rawSeconds: raw, echoSeconds: max(0, raw - total),
      echoShare: raw > 0 ? max(0, raw - total) / raw : 0, keptSeconds: total,
      meSeconds: seconds(slotSegments), secondsLeftMe: max(0, total - seconds(slotSegments)))
  }

  private static func relabeled(_ segment: TranscriptSegment, _ speaker: String?)
    -> TranscriptSegment
  {
    TranscriptSegment(
      start: segment.start, end: segment.end, text: segment.text, speakerID: speaker,
      channel: segment.channel, words: segment.words)
  }
}
