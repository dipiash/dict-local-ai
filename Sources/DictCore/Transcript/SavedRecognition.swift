import Foundation

public struct SavedRecognition: Codable, Equatable, Sendable {
  public struct Word: Codable, Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public var speaker: String?
    public init(text: String, start: Double, end: Double, speaker: String?) {
      self.text = text
      self.start = start
      self.end = end
      self.speaker = speaker
    }
  }
  public struct Segment: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var speaker: String?
    public var text: String
    public var channel: String?
    public init(
      start: Double, end: Double, speaker: String?, text: String, channel: String? = nil
    ) {
      self.start = start
      self.end = end
      self.speaker = speaker
      self.text = text
      self.channel = channel
    }
  }
  public struct Turn: Codable, Equatable, Sendable {
    public var id: String
    public var start: Double
    public var end: Double
    public init(id: String, start: Double, end: Double) {
      self.id = id
      self.start = start
      self.end = end
    }
  }
  public struct Model: Codable, Equatable, Sendable {
    public var name: String
    public var repository: String
    public var revision: String?
    public var preset: String?
    public init(name: String, repository: String, revision: String?, preset: String?) {
      self.name = name
      self.repository = repository
      self.revision = revision
      self.preset = preset
    }
  }
  public struct Hardware: Codable, Equatable, Sendable {
    public var model: String
    public var macos: String
    public var ramBytes: UInt64
    public init(model: String, macos: String, ramBytes: UInt64) {
      self.model = model
      self.macos = macos
      self.ramBytes = ramBytes
    }
  }

  public var segments: [Segment]?
  public var words: [Word]
  public var diarizerTurns: [Turn]?
  public var models: [String: Model]
  public var hardware: Hardware
  public var codeSha: String
  public var codeDirty: Bool?
  public var mode: String?
  public var warnings: [String]?
  public static let fileMode = "file"

  public init(
    segments: [TranscriptSegment], audit: DiarizationAudit?, models: [String: Model],
    hardware: Hardware, codeSha: String,
    codeDirty: Bool?, mode: String? = nil, warnings: [String] = []
  ) {
    self.mode = mode
    self.warnings = warnings.isEmpty ? nil : warnings
    self.segments = segments.map {
      Segment(
        start: $0.start, end: $0.end, speaker: $0.speakerID, text: $0.text, channel: $0.channel)
    }
    words = (audit?.words ?? []).map {
      Word(text: $0.text, start: $0.start, end: $0.end, speaker: $0.assignedSpeaker)
    }
    diarizerTurns = audit.map { $0.rawTurns.map { Turn(id: $0.id, start: $0.start, end: $0.end) } }
    self.models = models
    self.hardware = hardware
    self.codeSha = codeSha
    self.codeDirty = codeDirty
  }
}
