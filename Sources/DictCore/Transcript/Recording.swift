import Foundation

public enum RecordingCategory: String, Codable, CaseIterable, Sendable {
  case dictation, meeting, file
}

public enum RecordingTitle {
  public static let maximumLength = 200

  public static func trimmed(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public static func isBeingWritten(
    category: RecordingCategory, complete: Bool, interrupted: Bool
  ) -> Bool {
    category == .meeting && !complete && !interrupted
  }

  public static func fileBasename(_ title: String, maximumLength: Int = 120) -> String? {
    let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
    let cleaned = trimmed(
      title.unicodeScalars.map { forbidden.contains($0) ? " " : String($0) }.joined()
    ).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let cut = trimmed(String(cleaned.prefix(maximumLength)))
    let name = cut.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return name.isEmpty ? nil : name
  }
}

public struct RecordingSummary: Identifiable, Sendable, Equatable {
  public let id: UUID
  public let category: RecordingCategory
  public let title: String
  public let createdAt: Date
  public let duration: Double
  public let preview: String
  public let segmentCount: Int
  public let complete: Bool
  public let interrupted: Bool
  public let updatedAt: Date

  public init(
    id: UUID, category: RecordingCategory, title: String, createdAt: Date, duration: Double,
    preview: String, segmentCount: Int, complete: Bool, interrupted: Bool = false,
    updatedAt: Date = .distantPast
  ) {
    self.id = id
    self.category = category
    self.title = title
    self.createdAt = createdAt
    self.duration = duration
    self.preview = preview
    self.segmentCount = segmentCount
    self.complete = complete
    self.interrupted = interrupted
    self.updatedAt = updatedAt
  }
}

extension RecordingSummary {
  public var canRename: Bool {
    !RecordingTitle.isBeingWritten(category: category, complete: complete, interrupted: interrupted)
  }
}
