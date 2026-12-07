import AVFoundation
import DictApplication
import DictCore
import DictStorage
import Foundation
import Synchronization

final class MeetingJournal: MeetingJournalPort, Sendable {
  static let writer = DispatchQueue(label: "dict.meeting.journal", qos: .utility)
  private let folder: URL
  private let category: RecordingCategory
  private let selected = Mutex<UUID?>(nil)
  private let retrying = Mutex<UUID?>(nil)
  static let recovery = DispatchQueue(label: "dict.meeting.recovery", qos: .utility)
  private let errorHandler = Mutex<@MainActor @Sendable (Error) -> Void>({ _ in })
  private let uncreated = Mutex<Set<UUID>>([])
  private let nameBases = Mutex<[UUID: [String: String]]>([:])
  private let layoutBases = Mutex<[UUID: String]>([:])
  private struct FinishResult {
    let id: UUID
    let complete: Bool
    let written: Bool
  }
  private let lastFinish = Mutex<FinishResult?>(nil)
  private let createAttempts: Int
  private let retryDelay: TimeInterval

  init(
    directory: URL = MeetingJournal.directory, category: RecordingCategory = .meeting,
    createAttempts: Int = 4, retryDelay: TimeInterval = 0.25
  ) {
    folder = directory
    self.category = category
    self.createAttempts = createAttempts
    self.retryDelay = retryDelay
  }

  var onError: @MainActor @Sendable (Error) -> Void {
    get { errorHandler.withLock { $0 } }
    set { errorHandler.withLock { $0 = newValue } }
  }

  static var directory: URL { Paths.data }

  private static func database(in folder: URL) throws -> RecordingStore {
    if folder.standardizedFileURL == directory.standardizedFileURL {
      return try RecordingDatabase.require()
    }
    return try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"),
      audioDirectory: HistoryAudioFile.directory(in: folder),
      onEvent: { event, details in DiagnosticLog.shared.event("history-db", event, details) },
      activeAudio: { HistoryAudioFile.active })
  }

  @discardableResult func begin(_ transcript: FileTranscript) -> UUID {
    let id = UUID()
    selected.withLock { $0 = id }
    nameBases.withLock { $0[id] = transcript.speakerNames }
    layoutBases.withLock { $0[id] = nil }
    DiagnosticLog.shared.event("history-meeting", "begin_queued", "id=\(id.uuidString.prefix(8))")
    Self.writer.async { self.create(transcript, id: id) }
    return id
  }

  private func create(_ transcript: FileTranscript, id: UUID) {
    var failure: Error?
    for attempt in 1...max(1, createAttempts) {
      do {
        let store = try Self.database(in: folder)
        if (try? store.load(id)) != nil { return }
        _ = try store.create(
          transcript, category: category, id: id, date: transcript.startedAt ?? Date())
        return
      } catch {
        failure = error
        DiagnosticLog.shared.event(
          "history-meeting", "create_retry", "attempt=\(attempt) error_type=\(type(of: error))")
        if attempt < createAttempts { Thread.sleep(forTimeInterval: retryDelay) }
      }
    }
    uncreated.withLock { _ = $0.insert(id) }
    if let failure { fail(failure) }
  }

  func resumeRecord(_ id: UUID, with transcript: FileTranscript) {
    selected.withLock { $0 = id }
    nameBases.withLock { $0[id] = transcript.speakerNames }
    layoutBases.withLock { $0[id] = nil }
    DiagnosticLog.shared.event(
      "meeting", "autosave_resumed",
      "record=\(id.uuidString.prefix(8)) segments=\(transcript.segments.count)")
    Self.writer.async {
      do {
        try Self.database(in: self.folder).replace(
          id, transcript: transcript, baseSpeakerNames: transcript.speakerNames)
      } catch {
        self.fail(error)
      }
    }
  }

  func beginRetry(_ id: UUID, with transcript: FileTranscript) {
    selected.withLock { $0 = id }
    retrying.withLock { $0 = id }
    nameBases.withLock { $0[id] = transcript.speakerNames }
    layoutBases.withLock { $0[id] = nil }
    DiagnosticLog.shared.event(
      "meeting", "retry_begun", "record=\(id.uuidString.prefix(8))")
  }

  func append(_ segments: [TranscriptSegment], until: Double) {
    guard let id = selected.withLock({ $0 }), retrying.withLock({ $0 != id }) else { return }
    Self.writer.async {
      do { try Self.database(in: self.folder).append(id, segments: segments, until: until) } catch {
        self.fail(error)
      }
    }
  }

  func replaceSegments(_ segments: [TranscriptSegment], recognition: SavedRecognition? = nil) {
    guard let id = selected.withLock({ $0 }) else { return }
    Self.writer.async {
      do {
        let store = try Self.database(in: self.folder)
        guard var transcript = try store.load(id) else { return }
        transcript.segments = segments
        transcript.recognition = recognition
        try store.replace(id, transcript: transcript, baseSpeakerNames: transcript.speakerNames)
      } catch { self.fail(error) }
    }
  }

  func finish(duration: Double, complete: Bool) {
    guard
      let id = selected.withLock({ current -> UUID? in
        defer { current = nil }
        return current
      })
    else { return }
    retrying.withLock { $0 = nil }
    DiagnosticLog.shared.event(
      "history-meeting", "finish_queued",
      "id=\(id.uuidString.prefix(8)) duration=\(Int(duration)) complete=\(complete)")
    Self.writer.async {
      do {
        let store = try Self.database(in: self.folder)
        try store.finish(id, duration: duration, complete: complete)
        if let layout = try store.layoutHash(for: id) {
          self.layoutBases.withLock { $0[id] = layout }
        }
        self.lastFinish.withLock { $0 = FinishResult(id: id, complete: complete, written: true) }
        DispatchQueue.main.async {
          NotificationCenter.default.post(name: .recordingStoreDidChange, object: nil)
        }
      } catch {
        self.lastFinish.withLock { $0 = FinishResult(id: id, complete: complete, written: false) }
        self.fail(error)
      }
    }
  }

  func takeCompleteFinish(_ id: UUID) -> Bool {
    Self.writer.sync {}
    return lastFinish.withLock { result in
      guard let found = result, found.id == id, found.complete else { return false }
      result = nil
      return found.written
    }
  }

  func linkAudio(_ name: String, to id: UUID) throws {
    try Self.writer.sync {
      do { try Self.database(in: self.folder).setAudioReference(id: id, name: name) } catch let
        error
        as RecordingStorageError
      {
        guard error.kind == .missingRecord, self.uncreated.withLock({ $0.contains(id) }) else {
          throw error
        }
        throw RecordingStorageError(message: "Record was never created: \(id)", kind: .storage)
      }
    }
  }

  func linkOwnVoiceAudio(_ name: String, to id: UUID) throws {
    try Self.writer.sync {
      try Self.database(in: self.folder).setOwnVoiceAudioReference(id: id, name: name)
    }
  }

  func unlinkAudio(of id: UUID) throws {
    try Self.writer.sync { try Self.database(in: self.folder).clearAudioReference(id: id) }
  }

  func recoverInterrupted() {
    Self.recovery.async {
      do {
        let store = try Self.database(in: self.folder)
        let audio = HistoryAudioFile.directory(in: self.folder)
        let candidates = try store.recoveryCandidates()
        var checked: [String: Bool] = [:]
        for name in candidates.names {
          let plain = name == (name as NSString).lastPathComponent
          checked[name] = plain && HistoryAudioFile.isDecodable(audio.appendingPathComponent(name))
        }
        let active = HistoryAudioFile.active
        let recovered = try Self.writer.sync {
          try store.recoverInterruptedMeetings(
            checked: checked, candidates: candidates, active: active)
        }
        guard !recovered.isEmpty else { return }
        DiagnosticLog.shared.event("history-meeting", "recovered", "count=\(recovered.count)")
        DispatchQueue.main.async {
          NotificationCenter.default.post(name: .recordingStoreDidChange, object: nil)
        }
      } catch {
        DiagnosticLog.shared.event(
          "history-meeting", "recovery_failed", "error_type=\(type(of: error))")
      }
    }
  }

  func flush() {
    Self.recovery.sync {}
    Self.writer.sync {}
    DiagnosticLog.shared.event("history-meeting", "queue_flushed")
  }

  private func fail(_ error: Error) {
    DiagnosticLog.shared.event(
      "history-meeting", "autosave_failed", "error_type=\(type(of: error))")
    DispatchQueue.main.async {
      self.onError(error)
    }
  }

  func saved(retentionDays: Int, now: Date) throws -> [SavedMeeting] {
    flush()
    let store = try Self.database(in: folder)
    try store.prune(retentionDays: retentionDays, now: now)
    return try store.list(category: .meeting).compactMap { summary in
      guard let transcript = try store.load(summary.id) else { return nil }
      remember(summary.id, transcript)
      return SavedMeeting(id: summary.id, transcript: transcript, date: summary.createdAt)
    }
  }

  func read(_ id: UUID) throws -> FileTranscript? {
    flush()
    guard let transcript = try Self.database(in: folder).load(id) else { return nil }
    remember(id, transcript)
    return transcript
  }

  private func remember(_ id: UUID, _ transcript: FileTranscript) {
    nameBases.withLock { $0[id] = transcript.speakerNames }
    layoutBases.withLock { $0[id] = SpeakerLayout.hash(of: transcript.segments) }
  }

  @discardableResult
  func save(_ transcript: FileTranscript, to id: UUID? = nil) throws -> UUID {
    flush()
    let store = try Self.database(in: folder)
    if let id {
      guard let base = nameBases.withLock({ $0[id] }) else {
        throw RecordingStorageError(message: "No snapshot of the meeting: \(id)", kind: .conflict)
      }
      try store.replace(
        id, transcript: transcript, baseSpeakerNames: base,
        baseLayoutHash: layoutBases.withLock { $0[id] })
      remember(id, transcript)
      return id
    }
    let created = try store.create(
      transcript, category: .meeting, date: transcript.startedAt ?? Date())
    remember(created, transcript)
    return created
  }

  func delete(_ id: UUID) throws {
    flush()
    try Self.database(in: folder).delete(id)
    nameBases.withLock { $0[id] = nil }
    layoutBases.withLock { $0[id] = nil }
  }

  func deleteAll() throws {
    flush()
    try Self.database(in: folder).deleteAll(category: .meeting)
  }
}

extension Notification.Name {
  static let recordingStoreDidChange = Notification.Name("app.dictlocalai.recordings.changed")
  static let speakerSuggestionsDidChange = Notification.Name(
    "app.dictlocalai.speaker-suggestions.changed")
}
