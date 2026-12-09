import CSQLite
import DictApplication
import DictCore
import Foundation

public final class RecordingStore: RecordingHistoryRepository, @unchecked Sendable {
  let lock = NSRecursiveLock()
  var transactionDepth = 0
  let onEvent: @Sendable (String, String) -> Void
  private let url: URL
  private let audioDirectory: URL?
  private let removeFile: @Sendable (URL) -> Bool

  func traced<T>(
    _ operation: String, _ details: String, okDetails: ((T) -> String?)? = nil,
    body: () throws -> T
  ) throws -> T {
    let start = ProcessInfo.processInfo.systemUptime
    do {
      let result = try body()
      let millis = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
      if let okDetails {
        if let extra = okDetails(result) {
          onEvent(operation + "_ok", "\(details) \(extra) ms=\(millis)")
        }
      } else {
        onEvent(operation + "_ok", "\(details) ms=\(millis)")
      }
      return result
    } catch {
      let millis = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
      let code =
        (error as? RecordingStorageError)?.code
        ?? database.map { sqlite3_extended_errcode($0) } ?? -1
      onEvent(
        operation + "_failed",
        "\(details) ms=\(millis) sqlite_code=\(code) error_type=\(type(of: error))")
      throw error
    }
  }

  private let activeAudio: @Sendable () -> Set<String>
  var database: OpaquePointer?
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  let encoder = JSONEncoder()
  let decoder = JSONDecoder()

  public init(
    url: URL, audioDirectory: URL? = nil,
    onEvent: @escaping @Sendable (String, String) -> Void = { _, _ in },
    removeFile: @escaping @Sendable (URL) -> Bool = {
      (try? FileManager.default.removeItem(at: $0)) != nil
    },
    activeAudio: @escaping @Sendable () -> Set<String> = { [] }
  ) throws {
    self.activeAudio = activeAudio
    self.onEvent = onEvent
    self.url = url
    self.audioDirectory = audioDirectory
    self.removeFile = removeFile
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    var pointer: OpaquePointer?
    let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
    guard sqlite3_open_v2(url.path, &pointer, flags, nil) == SQLITE_OK, let pointer else {
      let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
      sqlite3_close(pointer)
      throw RecordingStorageError(message: "Could not open the recording database: \(message)")
    }
    database = pointer
    do {
      try execute("PRAGMA foreign_keys=ON")
      try execute("PRAGMA busy_timeout=5000")
      try execute("PRAGMA journal_mode=WAL")
      try execute("PRAGMA synchronous=FULL")
      try execute(
        """
        CREATE TABLE IF NOT EXISTS recordings (
          id TEXT PRIMARY KEY,
          category TEXT NOT NULL CHECK(category IN ('dictation','meeting','file')),
          title TEXT NOT NULL,
          created_at REAL NOT NULL,
          updated_at REAL NOT NULL,
          duration REAL NOT NULL DEFAULT 0,
          processed_until REAL NOT NULL DEFAULT 0,
          complete INTEGER NOT NULL DEFAULT 0,
          preview TEXT NOT NULL DEFAULT '',
          meta BLOB NOT NULL
        )
        """)
      try execute(
        """
        CREATE TABLE IF NOT EXISTS recording_segments (
          recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
          seq INTEGER NOT NULL,
          start REAL NOT NULL,
          end REAL NOT NULL,
          text TEXT NOT NULL,
          speaker_id TEXT,
          channel TEXT,
          PRIMARY KEY(recording_id, seq)
        )
        """)
      try execute(
        "CREATE INDEX IF NOT EXISTS idx_recording_kind_date ON recordings(category,created_at DESC)"
      )
      try execute("CREATE INDEX IF NOT EXISTS idx_recording_date ON recordings(created_at DESC)")
      try createVoiceLinkTables()
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      onEvent("open_ok", "schema=1 wal=true")
    } catch {
      onEvent(
        "open_failed",
        "error_type=\(type(of: error)) sqlite_code=\(sqlite3_extended_errcode(pointer))")
      sqlite3_close(pointer)
      database = nil
      throw error
    }
  }

  deinit {
    lock.lock()
    if let database { sqlite3_close(database) }
    lock.unlock()
  }

  func fail(_ context: String) -> RecordingStorageError {
    RecordingStorageError(
      message:
        "SQLite \(context): \(database.map { String(cString: sqlite3_errmsg($0)) } ?? "closed")",
      code: database.map { sqlite3_extended_errcode($0) })
  }

  func execute(_ sql: String) throws {
    guard let database, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
      throw fail("execute")
    }
  }

  func statement(_ sql: String) throws -> OpaquePointer {
    var stmt: OpaquePointer?
    guard let database, sqlite3_prepare_v2(database, sql, -1, &stmt, nil) == SQLITE_OK,
      let stmt
    else { throw fail("prepare") }
    return stmt
  }

  func text(_ value: String, at index: Int32, in stmt: OpaquePointer) {
    _ = value.withCString { sqlite3_bind_text(stmt, index, $0, -1, Self.transient) }
  }

  func blob(_ data: Data, at index: Int32, in stmt: OpaquePointer) {
    _ = data.withUnsafeBytes { bytes in
      sqlite3_bind_blob(stmt, index, bytes.baseAddress, Int32(bytes.count), Self.transient)
    }
  }

  func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
    guard let bytes = sqlite3_column_text(stmt, index) else { return "" }
    return String(cString: bytes)
  }

  func columnData(_ stmt: OpaquePointer, _ index: Int32) -> Data {
    let count = Int(sqlite3_column_bytes(stmt, index))
    guard count > 0, let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
    return Data(bytes: bytes, count: count)
  }

  func changed(_ stmt: OpaquePointer) throws {
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw fail("write") }
  }

  var purgeStepHook: (@Sendable (String, Int) throws -> Void)?
  public var beforeCommit: (@Sendable () -> Void)?
  var afterSnapshotLayoutRead: (@Sendable () -> Void)?

  func transactional<T>(_ operation: () throws -> T) throws -> T {
    if transactionDepth > 0 { return try operation() }
    transactionDepth += 1
    defer { transactionDepth -= 1 }
    try execute("BEGIN IMMEDIATE")
    do {
      let result = try operation()
      beforeCommit?()
      try execute("COMMIT")
      return result
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  public func create(
    _ transcript: FileTranscript, category: RecordingCategory, id: UUID = UUID(),
    date: Date = Date()
  ) throws -> UUID {
    return try traced(
      "create",
      "category=\(category.rawValue) id=\(id.uuidString.prefix(8)) segments=\(transcript.segments.count)"
    ) {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        let stmt = try statement(
          """
          INSERT INTO recordings
          (id,category,title,created_at,updated_at,duration,processed_until,complete,preview,meta)
          VALUES (?,?,?,?,?,?,?,?,?,?)
          """)
        defer { sqlite3_finalize(stmt) }
        text(id.uuidString, at: 1, in: stmt)
        text(category.rawValue, at: 2, in: stmt)
        text(transcript.source, at: 3, in: stmt)
        sqlite3_bind_double(stmt, 4, date.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 5, date.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 6, transcript.duration)
        sqlite3_bind_double(stmt, 7, transcript.processedUntil)
        sqlite3_bind_int(stmt, 8, transcript.complete ? 1 : 0)
        text(
          String(transcript.segments.map(\.text).joined(separator: " ").prefix(240)), at: 9,
          in: stmt)
        var meta = transcript
        meta.segments = []
        blob(try encoder.encode(meta), at: 10, in: stmt)
        try changed(stmt)
        try addSegments(id, transcript.segments, offset: 0)
      }
      return id

    }
  }

  private func addSegments(_ id: UUID, _ segments: [TranscriptSegment], offset: Int) throws {
    guard !segments.isEmpty else { return }
    let stmt = try statement(
      """
      INSERT INTO recording_segments
      (recording_id,seq,start,end,text,speaker_id,channel) VALUES (?,?,?,?,?,?,?)
      """)
    defer { sqlite3_finalize(stmt) }
    for (index, segment) in segments.enumerated() {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
      text(id.uuidString, at: 1, in: stmt)
      sqlite3_bind_int64(stmt, 2, Int64(offset + index))
      sqlite3_bind_double(stmt, 3, segment.start)
      sqlite3_bind_double(stmt, 4, segment.end)
      text(segment.text, at: 5, in: stmt)
      if let speaker = segment.speakerID { text(speaker, at: 6, in: stmt) }
      if let channel = segment.channel { text(channel, at: 7, in: stmt) }
      try changed(stmt)
    }
  }

  public func append(_ id: UUID, segments: [TranscriptSegment], until: Double) throws {
    try traced(
      "append", "id=\(id.uuidString.prefix(8)) segments=\(segments.count) until=\(Int(until))"
    ) {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        let count = try statement(
          "SELECT COALESCE(MAX(seq)+1, 0) FROM recording_segments WHERE recording_id=?")
        text(id.uuidString, at: 1, in: count)
        guard sqlite3_step(count) == SQLITE_ROW else {
          sqlite3_finalize(count)
          throw fail("count")
        }
        let offset = Int(sqlite3_column_int64(count, 0))
        sqlite3_finalize(count)
        try addSegments(id, segments, offset: offset)
        let update = try statement(
          """
          UPDATE recordings SET updated_at=?, processed_until=MAX(processed_until,?),
            duration=MAX(duration,?), preview=CASE WHEN preview='' THEN ? ELSE preview END
          WHERE id=?
          """)
        defer { sqlite3_finalize(update) }
        sqlite3_bind_double(update, 1, Date().timeIntervalSince1970)
        sqlite3_bind_double(update, 2, until)
        sqlite3_bind_double(update, 3, until)
        text(String(segments.map(\.text).joined(separator: " ").prefix(240)), at: 4, in: update)
        text(id.uuidString, at: 5, in: update)
        try changed(update)
      }

    }
  }

  public func replace(_ id: UUID, transcript: FileTranscript) throws {
    try replace(id, transcript: transcript, expecting: nil)
  }

  func replaceKeepingLinks(
    _ id: UUID, transcript: FileTranscript, expecting: FileTranscript, renamedSlot: String
  ) throws {
    try replace(
      id, transcript: transcript, expecting: expecting, baseSpeakerNames: nil,
      renamedSlot: renamedSlot)
  }

  private static func content(_ document: FileTranscript) -> FileTranscript {
    var copy = document
    copy.audioFile = nil
    copy.audioFileInProgress = nil
    copy.ownVoiceAudioFile = nil
    copy.ownVoiceAudioFileInProgress = nil
    copy.interrupted = nil
    return copy
  }

  private static func comparable(_ document: FileTranscript) -> FileTranscript {
    var copy = content(document)
    copy.speakerNames = [:]
    return copy
  }

  public func replace(_ id: UUID, transcript: FileTranscript, expecting: FileTranscript?) throws {
    try replace(id, transcript: transcript, expecting: expecting, baseSpeakerNames: nil)
  }

  public func replace(
    _ id: UUID, transcript: FileTranscript, baseSpeakerNames: [String: String],
    baseLayoutHash: String? = nil
  ) throws {
    try replace(
      id, transcript: transcript, expecting: nil, baseSpeakerNames: baseSpeakerNames,
      baseLayoutHash: baseLayoutHash)
  }

  private func replace(
    _ id: UUID, transcript: FileTranscript, expecting: FileTranscript?,
    baseSpeakerNames: [String: String]?, baseLayoutHash: String? = nil, renamedSlot: String? = nil
  ) throws {
    try traced("replace", "id=\(id.uuidString.prefix(8)) segments=\(transcript.segments.count)") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        if let expecting, try load(id).map(Self.comparable) != Self.comparable(expecting) {
          throw RecordingStorageError(message: "Recording changed: \(id)", kind: .conflict)
        }
        if let baseLayoutHash, try currentLayoutHash(id) != baseLayoutHash {
          throw RecordingStorageError(message: "Layout changed: \(id)", kind: .conflict)
        }
        let base = baseSpeakerNames ?? expecting?.speakerNames
        var meta = transcript
        meta.segments = []
        let stored = try storedMeta(id)
        let newLayout = SpeakerLayout.hash(of: transcript.segments)
        let hadVoiceRows = try hasVoiceRows(id)
        var oldLayout: String?
        if hadVoiceRows || base != nil { oldLayout = try currentLayoutHash(id) }
        if let base, let stored, newLayout == oldLayout {
          for slot in Set(base.keys).union(transcript.speakerNames.keys)
            .union(stored.speakerNames.keys)
          where transcript.speakerNames[slot] == base[slot] {
            meta.speakerNames[slot] = stored.speakerNames[slot]
          }
        }
        if renamedSlot != nil, let stored {
          for slot in Set(meta.speakerNames.keys).union(stored.speakerNames.keys)
          where slot != renamedSlot {
            meta.speakerNames[slot] = stored.speakerNames[slot]
          }
        }
        meta.audioFile = stored?.audioFile
        meta.audioFileInProgress = stored?.audioFileInProgress
        meta.ownVoiceAudioFile = stored?.ownVoiceAudioFile
        meta.ownVoiceAudioFileInProgress = stored?.ownVoiceAudioFileInProgress
        meta.interrupted = stored?.interrupted
        let update = try statement(
          """
          UPDATE recordings SET title=?,updated_at=?,duration=?,processed_until=?,
            complete=?,preview=?,meta=? WHERE id=?
          """)
        defer { sqlite3_finalize(update) }
        text(try customTitle(id, stored: stored) ?? transcript.source, at: 1, in: update)
        sqlite3_bind_double(update, 2, Date().timeIntervalSince1970)
        sqlite3_bind_double(update, 3, transcript.duration)
        sqlite3_bind_double(update, 4, transcript.processedUntil)
        sqlite3_bind_int(update, 5, transcript.complete ? 1 : 0)
        text(
          String(transcript.segments.map(\.text).joined(separator: " ").prefix(240)), at: 6,
          in: update)
        blob(try encoder.encode(meta), at: 7, in: update)
        text(id.uuidString, at: 8, in: update)
        try changed(update)
        guard sqlite3_changes(database) > 0 else {
          throw RecordingStorageError(message: "Recording not found: \(id)", kind: .missingRecord)
        }
        let remove = try statement("DELETE FROM recording_segments WHERE recording_id=?")
        text(id.uuidString, at: 1, in: remove)
        defer { sqlite3_finalize(remove) }
        try changed(remove)
        try addSegments(id, transcript.segments, offset: 0)
        if hadVoiceRows, oldLayout != newLayout {
          if let renamedSlot, let oldLayout {
            try carryLinks(id, exceptRenamed: renamedSlot, from: oldLayout, to: newLayout)
          } else {
            try applyLayoutChange(id)
          }
        }
      }

    }
  }

  private func customTitle(_ id: UUID, stored: FileTranscript?) throws -> String? {
    guard let stored else { return nil }
    let read = try statement("SELECT title FROM recordings WHERE id=?")
    defer { sqlite3_finalize(read) }
    text(id.uuidString, at: 1, in: read)
    guard sqlite3_step(read) == SQLITE_ROW else { return nil }
    let title = columnText(read, 0)
    return title == stored.source ? nil : title
  }

  @discardableResult
  public func rename(_ id: UUID, to title: String) throws -> String {
    try traced("rename", "id=\(id.uuidString.prefix(8)) length=\(title.count)") {
      let wanted = RecordingTitle.trimmed(title)
      guard wanted.count <= RecordingTitle.maximumLength else {
        throw RecordingStorageError(message: "Title is too long", kind: .invalidTitle)
      }
      lock.lock()
      defer { lock.unlock() }
      return try transactional {
        let read = try statement("SELECT meta,complete,category FROM recordings WHERE id=?")
        text(id.uuidString, at: 1, in: read)
        guard sqlite3_step(read) == SQLITE_ROW else {
          sqlite3_finalize(read)
          throw RecordingStorageError(message: "Recording not found: \(id)", kind: .missingRecord)
        }
        let complete = sqlite3_column_int(read, 1) != 0
        let metaData = columnData(read, 0)
        let category = RecordingCategory(rawValue: columnText(read, 2))
        sqlite3_finalize(read)
        let meta = try decoder.decode(FileTranscript.self, from: metaData)
        guard let category,
          !RecordingTitle.isBeingWritten(
            category: category, complete: complete, interrupted: meta.interrupted == true)
        else {
          throw RecordingStorageError(message: "Recording is not complete", kind: .inProgress)
        }
        let result = wanted.isEmpty ? meta.source : wanted
        let update = try statement("UPDATE recordings SET title=?,updated_at=? WHERE id=?")
        defer { sqlite3_finalize(update) }
        text(result, at: 1, in: update)
        sqlite3_bind_double(update, 2, Date().timeIntervalSince1970)
        text(id.uuidString, at: 3, in: update)
        try changed(update)
        return result
      }
    }
  }

  func storedMeta(_ id: UUID) throws -> FileTranscript? {
    let read = try statement("SELECT meta FROM recordings WHERE id=?")
    defer { sqlite3_finalize(read) }
    text(id.uuidString, at: 1, in: read)
    guard sqlite3_step(read) == SQLITE_ROW else { return nil }
    return try? decoder.decode(FileTranscript.self, from: columnData(read, 0))
  }

  public func finish(_ id: UUID, duration: Double, complete: Bool) throws {
    try traced(
      "finish", "id=\(id.uuidString.prefix(8)) complete=\(complete) duration=\(Int(duration))"
    ) {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        let read = try statement("SELECT meta FROM recordings WHERE id=?")
        text(id.uuidString, at: 1, in: read)
        guard sqlite3_step(read) == SQLITE_ROW else {
          sqlite3_finalize(read)
          throw RecordingStorageError(message: "Recording not found: \(id)", kind: .missingRecord)
        }
        var meta = try decoder.decode(FileTranscript.self, from: columnData(read, 0))
        sqlite3_finalize(read)
        meta.duration = max(duration, meta.duration)
        meta.complete = complete
        meta.interrupted = complete ? nil : true
        let update = try statement(
          """
          UPDATE recordings SET duration=MAX(duration,?),complete=?,updated_at=?,meta=? WHERE id=?
          """)
        defer { sqlite3_finalize(update) }
        sqlite3_bind_double(update, 1, duration)
        sqlite3_bind_int(update, 2, complete ? 1 : 0)
        sqlite3_bind_double(update, 3, Date().timeIntervalSince1970)
        blob(try encoder.encode(meta), at: 4, in: update)
        text(id.uuidString, at: 5, in: update)
        try changed(update)
      }

    }
  }

  public func load(_ id: UUID) throws -> FileTranscript? {
    return try traced("load", "id=\(id.uuidString.prefix(8))") {
      lock.lock()
      defer { lock.unlock() }
      let stmt = try statement(
        "SELECT meta,duration,processed_until,complete FROM recordings WHERE id=?")
      defer { sqlite3_finalize(stmt) }
      text(id.uuidString, at: 1, in: stmt)
      guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
      var transcript = try decoder.decode(FileTranscript.self, from: columnData(stmt, 0))
      transcript.duration = sqlite3_column_double(stmt, 1)
      transcript.processedUntil = sqlite3_column_double(stmt, 2)
      transcript.complete = sqlite3_column_int(stmt, 3) != 0
      let segments = try statement(
        """
        SELECT start,end,text,speaker_id,channel FROM recording_segments
        WHERE recording_id=? ORDER BY seq
        """)
      defer { sqlite3_finalize(segments) }
      text(id.uuidString, at: 1, in: segments)
      while sqlite3_step(segments) == SQLITE_ROW {
        let speaker =
          sqlite3_column_type(segments, 3) == SQLITE_NULL ? nil : columnText(segments, 3)
        let channel =
          sqlite3_column_type(segments, 4) == SQLITE_NULL ? nil : columnText(segments, 4)
        transcript.segments.append(
          TranscriptSegment(
            start: sqlite3_column_double(segments, 0), end: sqlite3_column_double(segments, 1),
            text: columnText(segments, 2), speakerID: speaker, channel: channel))
      }
      return transcript

    }
  }

  public func historyChangeToken() throws -> HistoryChangeToken? {
    lock.lock()
    defer { lock.unlock() }
    let stmt = try statement("PRAGMA data_version")
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { throw fail("history revision") }
    return HistoryChangeToken(
      localChanges: sqlite3_total_changes64(database),
      externalVersion: sqlite3_column_int64(stmt, 0))
  }

  public func list(category: RecordingCategory? = nil) throws -> [RecordingSummary] {
    return try traced("list", "category=\(category?.rawValue ?? "all")") {
      lock.lock()
      defer { lock.unlock() }
      let sql = """
        SELECT r.id,r.category,r.title,r.created_at,r.duration,r.preview,r.complete,r.updated_at,
               (SELECT COUNT(*) FROM recording_segments s WHERE s.recording_id=r.id),
               CASE WHEN r.complete=0 THEN r.meta END

        FROM recordings r \(category == nil ? "" : "WHERE r.category=?")
        ORDER BY r.created_at DESC
        """
      let stmt = try statement(sql)
      defer { sqlite3_finalize(stmt) }
      if let category { text(category.rawValue, at: 1, in: stmt) }
      var result: [RecordingSummary] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let id = UUID(uuidString: columnText(stmt, 0)),
          let kind = RecordingCategory(rawValue: columnText(stmt, 1))
        else { continue }
        result.append(
          RecordingSummary(
            id: id, category: kind, title: columnText(stmt, 2),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
            duration: sqlite3_column_double(stmt, 4), preview: columnText(stmt, 5),
            segmentCount: Int(sqlite3_column_int(stmt, 8)),
            complete: sqlite3_column_int(stmt, 6) != 0,
            interrupted: sqlite3_column_type(stmt, 9) != SQLITE_NULL
              && (try? decoder.decode(FileTranscript.self, from: columnData(stmt, 9)))?.interrupted
                == true,
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))))
      }
      return result

    }
  }

  public func delete(_ id: UUID) throws {
    try traced("delete", "id=\(id.uuidString.prefix(8))") {
      lock.lock()
      defer { lock.unlock() }

      let audio = try transactional {
        let audio = try audioFiles("SELECT meta FROM recordings WHERE id=?") {
          text(id.uuidString, at: 1, in: $0)
        }
        let stmt = try statement("DELETE FROM recordings WHERE id=?")
        defer { sqlite3_finalize(stmt) }
        text(id.uuidString, at: 1, in: stmt)
        try changed(stmt)
        return audio
      }
      removeAudio(audio)

    }
  }

  public func deleteAll(category: RecordingCategory? = nil) throws {
    try traced("deleteAll", "category=\(category?.rawValue ?? "all")") {
      lock.lock()
      defer { lock.unlock() }
      if let category {
        let audio = try transactional {
          let audio = try audioFiles("SELECT meta FROM recordings WHERE category=?") {
            text(category.rawValue, at: 1, in: $0)
          }
          let stmt = try statement("DELETE FROM recordings WHERE category=?")
          defer { sqlite3_finalize(stmt) }
          text(category.rawValue, at: 1, in: stmt)
          try changed(stmt)
          return audio
        }
        removeAudio(audio)
      } else {
        let audio = try transactional {
          let audio = try audioFiles("SELECT meta FROM recordings") { _ in }
          try execute("DELETE FROM recordings")
          return audio
        }
        removeAudio(audio)
        // Files younger than 10 minutes may belong to a recording in progress.
        removeOrphanedAudio(before: Date().addingTimeInterval(-600))
      }

    }
  }

  public func prune(retentionDays: Int, now: Date = Date()) throws {
    // Suppress empty reports from the once-per-minute pruning check.
    let okDetails: ((rows: Int, files: Int)) -> String? = { result in
      result.rows == 0 && result.files == 0 ? nil : "rows=\(result.rows)"
    }
    try traced("prune", "days=\(retentionDays)", okDetails: okDetails) {
      lock.lock()
      defer { lock.unlock() }
      let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
      let (audio, rows) = try transactional {
        let audio = try audioFiles("SELECT meta FROM recordings WHERE created_at < ?") {
          sqlite3_bind_double($0, 1, cutoff.timeIntervalSince1970)
        }
        let stmt = try statement("DELETE FROM recordings WHERE created_at < ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
        try changed(stmt)
        return (audio, Int(sqlite3_changes(database)))
      }
      let linked = removeAudio(audio, source: "record")
      let orphans = removeOrphanedAudio(before: cutoff)
      return (rows: rows, files: linked + orphans)
    }
  }
  public func audioUsage() -> AudioStorageUsage {
    lock.lock()
    defer { lock.unlock() }
    let files = storedAudioEntries()
    return AudioStorageUsage(files: files.count, bytes: files.reduce(0) { $0 + $1.bytes })
  }

  // Protect recent orphan files while their recording records may still be pending.
  private static let freshAudioSeconds: TimeInterval = 60

  /// Clears `audioFile` in every record and deletes all audio files except the ones in `active`.
  /// Texts, titles and times of the records stay as they are.
  public func clearSavedAudio(active: () -> Set<String>) throws -> AudioCleanupResult {
    let okDetails: (AudioCleanupResult) -> String? = { result in
      "files=\(result.files) skipped_active=\(result.skippedActive)"
    }
    return try traced("clearSavedAudio", "scope=all", okDetails: okDetails) {
      let plan = try planAudioCleanup(active: active)
      // File names are random UUIDs, so a new recording never takes a name from this list.
      var removed = 0
      var bytes: Int64 = 0
      for file in plan.doomed where removeFile(file.url) {
        removed += 1
        bytes += file.bytes
      }
      return AudioCleanupResult(files: removed, bytes: bytes, skippedActive: plan.skipped)
    }
  }

  public func setAudioReference(id: UUID, name: String) throws {

    let linker = try RecordingStore(
      url: url, audioDirectory: audioDirectory,
      onEvent: { [onEvent] event, details in if event != "open_ok" { onEvent(event, details) } })
    try linker.traced("setAudioReference", "scope=audio_link id=\(id.uuidString.prefix(8))") {
      try linker.updateMeta(id) {
        $0.audioFile = name
        $0.audioFileInProgress = nil
      }
    }
  }

  public func clearAudioReference(id: UUID) throws {
    let linker = try RecordingStore(
      url: url, audioDirectory: audioDirectory,
      onEvent: { [onEvent] event, details in if event != "open_ok" { onEvent(event, details) } })
    try linker.traced("clearAudioReference", "scope=audio_link id=\(id.uuidString.prefix(8))") {
      try linker.updateMeta(id) {
        $0.audioFile = nil
        $0.audioFileInProgress = nil
      }
    }
  }

  public func setOwnVoiceAudioReference(id: UUID, name: String) throws {
    let linker = try RecordingStore(
      url: url, audioDirectory: audioDirectory,
      onEvent: { [onEvent] event, details in if event != "open_ok" { onEvent(event, details) } })
    try linker.traced("setOwnVoiceAudioReference", "scope=audio_link id=\(id.uuidString.prefix(8))")
    {
      try linker.updateMeta(id) {
        $0.ownVoiceAudioFile = name
        $0.ownVoiceAudioFileInProgress = nil
      }
    }
  }

  public func setAudioInProgress(id: UUID, name: String) throws {
    let writer = try RecordingStore(
      url: url, audioDirectory: audioDirectory,
      onEvent: { [onEvent] event, details in if event != "open_ok" { onEvent(event, details) } })
    try writer.traced("setAudioInProgress", "scope=audio_progress id=\(id.uuidString.prefix(8))") {
      try writer.updateMeta(id) { if $0.audioFile == nil { $0.audioFileInProgress = name } }
    }
  }

  public struct RecoveryCandidates: Sendable {
    public var names = Set<String>()
    var meetings = Set<UUID>()
    var pending: [UUID: String] = [:]
    var pendingOwnVoice: [UUID: String] = [:]
  }

  public func recoveryCandidates() throws -> RecoveryCandidates {
    lock.lock()
    defer { lock.unlock() }
    var result = RecoveryCandidates()
    let stmt = try statement("SELECT id,category,complete,meta FROM recordings")
    defer { sqlite3_finalize(stmt) }
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let meta = try? decoder.decode(FileTranscript.self, from: columnData(stmt, 3)),
        let id = UUID(uuidString: columnText(stmt, 0))
      else { continue }
      if let name = meta.audioFileInProgress {
        result.names.insert(name)
        result.pending[id] = name
      }
      if let name = meta.ownVoiceAudioFileInProgress {
        result.names.insert(name)
        result.pendingOwnVoice[id] = name
      }

      let live = [RecordingCategory.meeting, .dictation].map(\.rawValue)
      if live.contains(columnText(stmt, 1)),
        sqlite3_column_int(stmt, 2) == 0, meta.interrupted != true
      {
        result.meetings.insert(id)
        if let name = meta.audioFile { result.names.insert(name) }
        if let name = meta.ownVoiceAudioFile { result.names.insert(name) }
      }
    }
    return result
  }

  public func recoverInterruptedMeetings(isPlayable: (String) -> Bool) throws -> [UUID] {
    let candidates = try recoveryCandidates()
    var checked: [String: Bool] = [:]
    for name in candidates.names { checked[name] = isPlayable(name) }
    return try recoverInterruptedMeetings(checked: checked, candidates: candidates)
  }

  public func recoverInterruptedMeetings(
    checked: [String: Bool], candidates: RecoveryCandidates? = nil, active: Set<String> = []
  ) throws -> [UUID] {
    let okDetails: ([UUID]) -> String? = { $0.isEmpty ? nil : "recovered=\($0.count)" }
    return try traced("recoverInterruptedMeetings", "category=meeting", okDetails: okDetails) {
      let candidates = try candidates ?? recoveryCandidates()
      lock.lock()
      defer { lock.unlock() }
      var recovered: [UUID] = []
      for id in candidates.meetings.union(candidates.pending.keys)
        .union(candidates.pendingOwnVoice.keys)
      {
        var transcript: FileTranscript?
        if candidates.meetings.contains(id) {
          do {

            if let current = try load(id), !current.complete, current.interrupted != true {
              transcript = current
              transcript?.suggestNames()
            }
          } catch is DecodingError {

            onEvent("recoverInterruptedMeetings_skipped", "id=\(id.uuidString.prefix(8))")
            continue
          }
        }
        let expected = candidates.pending[id]
        let expectedOwnVoice = candidates.pendingOwnVoice[id]
        guard transcript != nil || expected != nil || expectedOwnVoice != nil else { continue }
        do {
          try updateMeta(id) { meta in
            if let transcript {
              meta.interrupted = true
              meta.speakerNameSuggestions = transcript.speakerNameSuggestions
              if let name = meta.audioFile, checked[name] == false { meta.audioFile = nil }
              if let name = meta.ownVoiceAudioFile, checked[name] == false {
                meta.ownVoiceAudioFile = nil
              }
            }

            if let name = meta.audioFileInProgress, name == expected, !active.contains(name),
              let decodes = checked[name]
            {
              if decodes, meta.audioFile == nil { meta.audioFile = name }
              meta.audioFileInProgress = nil
            }
            if let name = meta.ownVoiceAudioFileInProgress, name == expectedOwnVoice,
              !active.contains(name), let decodes = checked[name]
            {
              if decodes, meta.ownVoiceAudioFile == nil { meta.ownVoiceAudioFile = name }
              meta.ownVoiceAudioFileInProgress = nil
            }
          }
        } catch let error as RecordingStorageError where error.kind == .missingRecord {
          continue
        }
        if transcript != nil { recovered.append(id) }
      }
      return recovered
    }
  }

  public func recoverPendingAudio(isPlayable: (String) -> Bool) throws {
    let pending = try pendingAudio()
    for (id, name) in pending where !activeAudio().contains(name) {
      let playable = Self.isAudioName(name) && isPlayable(name)
      do {
        try updateMeta(id) { meta in
          guard meta.audioFileInProgress == name, !activeAudio().contains(name) else { return }
          if playable, meta.audioFile == nil { meta.audioFile = name }
          meta.audioFileInProgress = nil
        }
      } catch let error as RecordingStorageError where error.kind == .missingRecord {
        continue
      }
    }
  }

  private func pendingAudio() throws -> [(UUID, String)] {
    lock.lock()
    defer { lock.unlock() }
    let stmt = try statement("SELECT id,meta FROM recordings")
    defer { sqlite3_finalize(stmt) }
    var pending: [(UUID, String)] = []
    var result = sqlite3_step(stmt)
    while result == SQLITE_ROW {
      if let id = UUID(uuidString: columnText(stmt, 0)),
        let name = try decoder.decode(FileTranscript.self, from: columnData(stmt, 1))
          .audioFileInProgress
      {
        pending.append((id, name))
      }
      result = sqlite3_step(stmt)
    }
    guard result == SQLITE_DONE else { throw fail("read pending audio") }
    return pending
  }

  private static func isAudioName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
  }

  private func updateMeta(_ id: UUID, _ change: (inout FileTranscript) -> Void) throws {
    lock.lock()
    defer { lock.unlock() }
    try transactional {
      let read = try statement("SELECT meta FROM recordings WHERE id=?")
      text(id.uuidString, at: 1, in: read)
      let step = sqlite3_step(read)
      guard step == SQLITE_ROW else {
        sqlite3_finalize(read)

        guard step == SQLITE_DONE else { throw fail("read") }
        throw RecordingStorageError(message: "Recording not found: \(id)", kind: .missingRecord)
      }
      var meta = try decoder.decode(FileTranscript.self, from: columnData(read, 0))
      sqlite3_finalize(read)
      change(&meta)
      let update = try statement("UPDATE recordings SET meta=?,updated_at=? WHERE id=?")
      defer { sqlite3_finalize(update) }
      blob(try encoder.encode(meta), at: 1, in: update)
      sqlite3_bind_double(update, 2, Date().timeIntervalSince1970)
      text(id.uuidString, at: 3, in: update)
      try changed(update)
    }
  }

  // Holds the lock only while rows change, so saving a dictation never waits for file deletes.
  private func planAudioCleanup(active: () -> Set<String>) throws -> (
    doomed: [(url: URL, bytes: Int64)], skipped: Int
  ) {
    lock.lock()
    defer { lock.unlock() }
    let (keep, linked) = try transactional {
      let keep = active()
      let linked = try recordsReferencingAudio()
      let update = try statement("UPDATE recordings SET meta=? WHERE id=?")
      defer { sqlite3_finalize(update) }
      for (id, meta) in linked {
        var cleared = meta
        if let name = meta.audioFile, !name.isEmpty, !keep.contains(name) {
          cleared.audioFile = nil
        }
        if let name = meta.audioFileInProgress, !keep.contains(name) {
          cleared.audioFileInProgress = nil
        }
        if let name = meta.ownVoiceAudioFile, !keep.contains(name) {
          cleared.ownVoiceAudioFile = nil
        }
        if let name = meta.ownVoiceAudioFileInProgress, !keep.contains(name) {
          cleared.ownVoiceAudioFileInProgress = nil
        }
        guard cleared != meta else { continue }
        sqlite3_reset(update)
        blob(try encoder.encode(cleared), at: 1, in: update)
        text(id, at: 2, in: update)
        try changed(update)
      }
      return (keep, linked)
    }
    let linkedNames = Set(
      linked.flatMap { [$0.1.audioFile, $0.1.ownVoiceAudioFile].compactMap { $0 } })
    let now = Date()
    var doomed: [(url: URL, bytes: Int64)] = []
    var skipped = 0
    for entry in storedAudioEntries() {
      let fresh = now.timeIntervalSince(entry.modified) < Self.freshAudioSeconds
      if keep.contains(entry.name) || (fresh && !linkedNames.contains(entry.name)) {
        skipped += 1
      } else {
        doomed.append((entry.url, entry.bytes))
      }
    }
    return (doomed, skipped)
  }

  private func recordsReferencingAudio() throws -> [(String, FileTranscript)] {
    let stmt = try statement("SELECT id,meta FROM recordings")
    defer { sqlite3_finalize(stmt) }
    var result: [(String, FileTranscript)] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let meta = try? decoder.decode(FileTranscript.self, from: columnData(stmt, 1)),
        !(meta.audioFile ?? "").isEmpty || meta.audioFileInProgress != nil
          || meta.ownVoiceAudioFile != nil || meta.ownVoiceAudioFileInProgress != nil
      else { continue }
      result.append((columnText(stmt, 0), meta))
    }
    return result
  }

  private func storedAudioEntries() -> [(name: String, url: URL, bytes: Int64, modified: Date)] {
    guard let audioDirectory,
      let urls = try? FileManager.default.contentsOfDirectory(
        at: audioDirectory,
        includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
        options: [.skipsHiddenFiles])
    else { return [] }
    return urls.compactMap { url in
      guard
        let values = try? url.resourceValues(forKeys: [
          .fileSizeKey, .contentModificationDateKey, .isRegularFileKey,
        ]), values.isRegularFile == true
      else { return nil }
      return (
        url.lastPathComponent, url, Int64(values.fileSize ?? 0),
        values.contentModificationDate ?? .distantPast
      )
    }
  }

  private struct StoredAudioReference: Decodable {
    let audioFile: String?
    let audioFileInProgress: String?
    let ownVoiceAudioFile: String?
    let ownVoiceAudioFileInProgress: String?
  }

  private func audioFiles(_ sql: String, bind: (OpaquePointer) -> Void) throws -> [String] {
    guard audioDirectory != nil else { return [] }
    let stmt = try statement(sql)
    defer { sqlite3_finalize(stmt) }
    bind(stmt)
    var names: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard
        let reference = try? decoder.decode(StoredAudioReference.self, from: columnData(stmt, 0))
      else { continue }
      if let name = reference.audioFile { names.append(name) }
      if let name = reference.ownVoiceAudioFile { names.append(name) }

      for name in [reference.audioFileInProgress, reference.ownVoiceAudioFileInProgress] {
        if let name, !activeAudio().contains(name) { names.append(name) }
      }
    }
    return names
  }

  // Delete audio after removing its row so failed record deletion leaves the audio intact.
  @discardableResult
  private func removeAudio(_ names: [String], source: String = "record") -> Int {
    guard let audioDirectory else { return 0 }
    var removed = 0
    for name in names where !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") {
      guard !activeAudio().contains(name) else { continue }
      if (try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(name)))
        != nil
      {
        removed += 1
      }
    }
    if !names.isEmpty {
      onEvent("audio_removed", "source=\(source) files=\(removed) linked=\(names.count)")
    }
    return names.count
  }

  // Covers audio of recordings that were never saved, for example after a crash.
  @discardableResult
  private func removeOrphanedAudio(before cutoff: Date) -> Int {
    guard let audioDirectory,
      let files = try? FileManager.default.contentsOfDirectory(
        at: audioDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return 0 }
    let old = files.filter {
      let modified = try? $0.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate
      return modified.map { $0 < cutoff } ?? false
    }
    return removeAudio(old.map(\.lastPathComponent), source: "orphan")
  }
}
