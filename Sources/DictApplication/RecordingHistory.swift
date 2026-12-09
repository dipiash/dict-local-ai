import DictCore
import Foundation

public struct RecordingStorageError: LocalizedError, Sendable {
  public enum Kind: Sendable {
    case storage, missingRecord, conflict, invalidTitle, inProgress
  }

  public let kind: Kind
  public let message: String
  public let code: Int32?
  public init(message: String, code: Int32? = nil, kind: Kind = .storage) {
    self.kind = kind
    self.message = message
    self.code = code
  }
  public var errorDescription: String? { message }
}

public protocol RecordingWriter: Sendable {
  func create(
    _ transcript: FileTranscript, category: RecordingCategory, id: UUID, date: Date
  ) throws -> UUID
  func setAudioReference(id: UUID, name: String) throws
  func setAudioInProgress(id: UUID, name: String) throws
  func clearAudioReference(id: UUID) throws
}

extension RecordingWriter {
  public func clearAudioReference(id: UUID) throws {}
  public func setAudioReference(id: UUID, name: String) throws {}
  public func setAudioInProgress(id: UUID, name: String) throws {}
}

public struct AudioStorageUsage: Equatable, Sendable {
  public let files: Int
  public let bytes: Int64
  public init(files: Int, bytes: Int64) {
    self.files = files
    self.bytes = bytes
  }
}

public struct AudioCleanupResult: Equatable, Sendable {
  public let files: Int
  public let bytes: Int64
  /// Files retained because an active recording still uses them.
  public let skippedActive: Int
  public init(files: Int, bytes: Int64, skippedActive: Int) {
    self.files = files
    self.bytes = bytes
    self.skippedActive = skippedActive
  }
}

extension RecordingHistoryRepository {
  public func replace(_ id: UUID, transcript: FileTranscript, expecting: FileTranscript?) throws {
    try replace(id, transcript: transcript)
  }
}

public protocol RecordingHistoryRepository: RecordingWriter {
  func load(_ id: UUID) throws -> FileTranscript?
  func list(category: RecordingCategory?) throws -> [RecordingSummary]
  func replace(_ id: UUID, transcript: FileTranscript) throws
  func replace(_ id: UUID, transcript: FileTranscript, expecting: FileTranscript?) throws
  @discardableResult func rename(_ id: UUID, to title: String) throws -> String
  func delete(_ id: UUID) throws
  func deleteAll(category: RecordingCategory?) throws
  func prune(retentionDays: Int, now: Date) throws
  func historyChangeToken() throws -> HistoryChangeToken?
  func audioUsage() -> AudioStorageUsage
  /// `active` is read once under the store lock; the 60 s age window keeps a recording that starts later.
  func clearSavedAudio(active: () -> Set<String>) throws -> AudioCleanupResult
}

public struct HistoryChangeToken: Equatable, Sendable {
  public let localChanges: Int64
  public let externalVersion: Int64

  public init(localChanges: Int64, externalVersion: Int64) {
    self.localChanges = localChanges
    self.externalVersion = externalVersion
  }
}

extension RecordingHistoryRepository {
  public func historyChangeToken() throws -> HistoryChangeToken? { nil }
}

public enum RecordingRetention {
  public static let days = 30
}

public struct RecordingHistory: Sendable {
  private let repository: @Sendable () throws -> any RecordingHistoryRepository

  public init(repository: @escaping @Sendable () throws -> any RecordingHistoryRepository) {
    self.repository = repository
  }

  public func recent(now: Date = Date()) throws -> [RecordingSummary] {
    try recentSnapshot(now: now).entries
  }

  public func recentSnapshot(now: Date = Date()) throws -> (
    entries: [RecordingSummary], token: HistoryChangeToken?
  ) {
    let store = try repository()
    try store.prune(retentionDays: RecordingRetention.days, now: now)
    let token = try? store.historyChangeToken()
    return (try store.list(category: nil), token)
  }

  public func maintain(now: Date = Date()) throws -> HistoryChangeToken? {
    let store = try repository()
    try store.prune(retentionDays: RecordingRetention.days, now: now)
    return try store.historyChangeToken()
  }

  public func load(_ id: UUID) throws -> FileTranscript? {
    try repository().load(id)
  }

  public func saveDraft(_ draft: HistoryDraft, expecting: FileTranscript? = nil) throws -> Bool {
    guard draft.isDirty, let id = draft.id, let document = draft.document else { return false }
    try repository().replace(id, transcript: document, expecting: expecting)
    return true
  }

  @discardableResult public func rename(_ id: UUID, to title: String) throws -> String {
    try repository().rename(id, to: title)
  }

  public func delete(_ id: UUID) throws {
    try repository().delete(id)
  }

  public func clear(category: RecordingCategory?) throws {
    try repository().deleteAll(category: category)
  }

  public func audioUsage() throws -> AudioStorageUsage {
    try repository().audioUsage()
  }

  public func clearSavedAudio(active: () -> Set<String>) throws -> AudioCleanupResult {
    try repository().clearSavedAudio(active: active)
  }
}
