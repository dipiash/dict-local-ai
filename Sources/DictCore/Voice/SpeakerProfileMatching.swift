import Foundation

public enum SpeakerProfileMatching {
  public static func isReply(speakerID: String?) -> Bool {
    speakerID != nil && speakerID != OwnVoice.speakerID && speakerID != OwnVoice.provisionalID
  }

  public static func turns(
    segments: [TranscriptSegment], minimumSeconds: Double,
    vectorOf: (TranscriptSegment) throws -> [Float]?
  ) rethrows -> [VoiceProfileMatcher.Turn] {
    var turns: [VoiceProfileMatcher.Turn] = []
    for (index, segment) in segments.enumerated() {
      guard isReply(speakerID: segment.speakerID),
        let speaker = segment.speakerID
      else { continue }
      let seconds = segment.end - segment.start
      let vector = seconds >= minimumSeconds ? try vectorOf(segment) : nil
      turns.append(.init(id: index, speaker: speaker, seconds: seconds, vector: vector))
    }
    return turns
  }

  public static func match(
    segments: [TranscriptSegment], matcher: VoiceProfileMatcher,
    vectorOf: (TranscriptSegment) throws -> [Float]?
  ) rethrows -> VoiceProfileMatcher.Outcome {
    let turns = try turns(
      segments: segments, minimumSeconds: matcher.settings.minimumTurnSeconds, vectorOf: vectorOf)
    return matcher.match(turns: turns)
  }
}

public enum VoiceProfileFiles {
  public enum LoadError: Error, Equatable {
    case folderUnreadable
    case noProfiles
    case unreadableFile
    case modelMismatch
  }

  private struct Document: Codable {
    let modelID: String
    let vectors: [[Float]]
    private enum CodingKeys: String, CodingKey {
      case modelID = "model_id"
      case vectors
    }
  }

  public static func load(
    directory: URL, modelID: String
  ) throws -> [VoiceProfileMatcher.Profile] {
    guard
      let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
    else { throw LoadError.folderUnreadable }
    var profiles: [VoiceProfileMatcher.Profile] = []
    for name in names.sorted() where name.hasSuffix(".json") {
      let label = String(name.dropLast(".json".count))
      guard
        let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
        let document = try? JSONDecoder().decode(Document.self, from: data)
      else { throw LoadError.unreadableFile }
      guard document.modelID == modelID else { throw LoadError.modelMismatch }
      profiles.append(.init(label: label, vectors: document.vectors))
    }
    guard !profiles.isEmpty else { throw LoadError.noProfiles }
    return profiles
  }

  public static func write(
    _ profile: VoiceProfileMatcher.Profile, modelID: String, to directory: URL
  ) throws {
    let data = try JSONEncoder().encode(Document(modelID: modelID, vectors: profile.vectors))
    try data.write(
      to: directory.appendingPathComponent(profile.label + ".json"), options: .atomic)
  }
}
