import CSQLite
import DictCore
import Foundation

public enum AssignmentKind: String, Sendable {
  case manualAssign = "manual_assign"
  case manualReject = "manual_reject"
  case auto
}

public enum AutoMode: String, Sendable {
  case suggested, applied
}

public struct SpeakerAssignment: Equatable, Sendable {
  public var pendingKey: String { "\(kind.rawValue):\(personID.uuidString)" }

  public let recordingID: UUID
  public let speakerSlot: String
  public let personID: UUID
  public let kind: AssignmentKind
  public let mode: AutoMode?
  public let modelID: String?
  public let runID: String?
  public let layoutHash: String
  public let stale: Bool
}

public enum PersonCheck: Sendable {
  case eligible
  case missing
  case refused
}

public enum PurgeScope: String, Sendable {
  case person, samples, merge, all
}

public struct PurgeRecord: Equatable, Sendable {
  public let id: UUID
  public let scope: PurgeScope
  public let personID: UUID?
  public let sampleID: UUID?
  public let targetPersonID: UUID?
  public let removeNames: Bool
  public let step: Int

  func affects(_ person: UUID) -> Bool {
    scope == .all || personID == person || targetPersonID == person
  }
}

public struct MatchingRun: Equatable, Sendable {
  public let runID: String
  public let recordingID: UUID
  public let speakerSlot: String
  public let stateVersion: Int
  public let layoutHash: String
  public let audioFile: String?
  public let ownVoiceAudioFile: String?
  public let modelID: String
}

public enum VoiceLinkError: Error, Equatable, Sendable, LocalizedError {
  public enum Rejection: String, Sendable {
    case runSuperseded, slotChanged, layoutChanged, manualChoiceExists, personNotEligible
  }
  case blocked
  case resultRejected(Rejection)
  case recordingMissing
  case slotMissing
  case layoutMismatch
  case purgeOverlaps

  public var errorDescription: String? {
    switch self {
    case .blocked: return "A deletion that covers this person is not finished."
    case .resultRejected(let reason): return "The result was rejected: \(reason.rawValue)."
    case .recordingMissing: return "The recording does not exist."
    case .slotMissing: return "The speaker slot is not in the recording."
    case .layoutMismatch: return "The speaker layout of the recording changed."
    case .purgeOverlaps: return "Another unfinished deletion covers the same person."
    }
  }
}

public struct MergeOutcome: Equatable, Sendable {
  public let contradictions: Int
}

public struct ReconcileOutcome: Equatable, Sendable {
  public let autoRemoved: Int
  public let linksRemoved: Int
}

enum SQLValue {
  case text(String)
  case int(Int)
  case double(Double)
  case null
}

extension RecordingStore {
  func createVoiceLinkTables() throws {
    try execute(
      """
      CREATE TABLE IF NOT EXISTS speaker_assignments (
        recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
        speaker_slot TEXT NOT NULL,
        person_id TEXT NOT NULL,
        kind TEXT NOT NULL CHECK(kind IN ('manual_assign','manual_reject','auto')),
        mode TEXT CHECK(mode IN ('suggested','applied')),
        model_id TEXT,
        run_id TEXT,
        layout_hash TEXT NOT NULL,
        stale INTEGER NOT NULL DEFAULT 0,
        created_at REAL NOT NULL,
        CHECK(
          (kind = 'auto' AND mode IS NOT NULL AND model_id IS NOT NULL AND run_id IS NOT NULL)
          OR (kind != 'auto' AND mode IS NULL AND model_id IS NULL AND run_id IS NULL))
      )
      """)
    try execute(
      """
      CREATE UNIQUE INDEX IF NOT EXISTS idx_assign_manual
      ON speaker_assignments(recording_id, speaker_slot) WHERE kind = 'manual_assign'
      """)
    try execute(
      """
      CREATE UNIQUE INDEX IF NOT EXISTS idx_assign_auto
      ON speaker_assignments(recording_id, speaker_slot) WHERE kind = 'auto'
      """)
    try execute(
      """
      CREATE UNIQUE INDEX IF NOT EXISTS idx_assign_reject
      ON speaker_assignments(recording_id, speaker_slot, person_id) WHERE kind = 'manual_reject'
      """)
    try execute(
      "CREATE INDEX IF NOT EXISTS idx_assign_person ON speaker_assignments(person_id)")
    try execute(
      """
      CREATE TABLE IF NOT EXISTS slot_state (
        recording_id TEXT NOT NULL REFERENCES recordings(id) ON DELETE CASCADE,
        speaker_slot TEXT NOT NULL,
        state_version INTEGER NOT NULL DEFAULT 0,
        active_run_id TEXT,
        PRIMARY KEY(recording_id, speaker_slot)
      )
      """)
    try execute(
      """
      CREATE TABLE IF NOT EXISTS purge_log (
        id TEXT PRIMARY KEY,
        scope TEXT NOT NULL CHECK(scope IN ('person','samples','merge','all')),
        person_id TEXT,
        sample_id TEXT,
        target_person_id TEXT,
        remove_names INTEGER NOT NULL DEFAULT 0,
        step INTEGER NOT NULL DEFAULT 1,
        created_at REAL NOT NULL
      )
      """)
  }

  @discardableResult
  func run(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
    let stmt = try statement(sql)
    defer { sqlite3_finalize(stmt) }
    bind(values, to: stmt)
    try changed(stmt)
    return Int(sqlite3_changes(database))
  }

  func query<T>(
    _ sql: String, _ values: [SQLValue] = [], _ read: (OpaquePointer) throws -> T
  ) throws -> [T] {
    let stmt = try statement(sql)
    defer { sqlite3_finalize(stmt) }
    bind(values, to: stmt)
    var result: [T] = []
    while true {
      let code = sqlite3_step(stmt)
      if code == SQLITE_DONE { return result }
      guard code == SQLITE_ROW else { throw fail("read") }
      result.append(try read(stmt))
    }
  }

  private func bind(_ values: [SQLValue], to stmt: OpaquePointer) {
    for (offset, value) in values.enumerated() {
      let index = Int32(offset + 1)
      switch value {
      case .text(let string): text(string, at: index, in: stmt)
      case .int(let number): sqlite3_bind_int64(stmt, index, Int64(number))
      case .double(let number): sqlite3_bind_double(stmt, index, number)
      case .null: sqlite3_bind_null(stmt, index)
      }
    }
  }

  private func optionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : columnText(stmt, index)
  }

  private func now() -> SQLValue { .double(Date().timeIntervalSince1970) }

  public func layoutHash(for id: UUID) throws -> String? {
    try traced(
      "layout_hash", "id=\(id.uuidString.prefix(8))", okDetails: { _ in nil },
      body: {
        lock.lock()
        defer { lock.unlock() }
        return try currentLayoutHash(id)
      })
  }

  public func category(of id: UUID) throws -> RecordingCategory? {
    lock.lock()
    defer { lock.unlock() }
    return try query(
      "SELECT category FROM recordings WHERE id=?", [.text(id.uuidString)], { columnText($0, 0) }
    ).first.flatMap(RecordingCategory.init(rawValue:))
  }

  func currentLayoutHash(_ id: UUID) throws -> String? {
    guard
      try query("SELECT 1 FROM recordings WHERE id=?", [.text(id.uuidString)], { _ in 1 }).first
        != nil
    else { return nil }
    let segments = try query(
      "SELECT start,end,speaker_id FROM recording_segments WHERE recording_id=?",
      [.text(id.uuidString)]
    ) { stmt in
      TranscriptSegment(
        start: sqlite3_column_double(stmt, 0), end: sqlite3_column_double(stmt, 1), text: "",
        speakerID: optionalText(stmt, 2))
    }
    return SpeakerLayout.hash(of: segments)
  }

  public func linksSnapshot(for id: UUID) throws -> (layoutHash: String, rows: [SpeakerAssignment])?
  {
    try traced(
      "assignments_read", "id=\(id.uuidString.prefix(8))", okDetails: { _ in nil },
      body: {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN")
        defer { try? execute("COMMIT") }
        guard let layout = try currentLayoutHash(id) else { return nil }
        afterSnapshotLayoutRead?()
        return (layout, try assignmentRowsLocked(id))
      })
  }

  public func assignments(for id: UUID) throws -> [SpeakerAssignment] {
    try traced(
      "assignments_read", "id=\(id.uuidString.prefix(8))", okDetails: { _ in nil },
      body: {
        lock.lock()
        defer { lock.unlock() }
        return try assignmentRowsLocked(id)
      })
  }

  private func assignmentRowsLocked(_ id: UUID) throws -> [SpeakerAssignment] {
    try query(
      """
      SELECT recording_id,speaker_slot,person_id,kind,mode,model_id,run_id,layout_hash,stale
      FROM speaker_assignments WHERE recording_id=? ORDER BY speaker_slot,kind,person_id
      """, [.text(id.uuidString)]
    ) { stmt in
      SpeakerAssignment(
        recordingID: UUID(uuidString: columnText(stmt, 0)) ?? id,
        speakerSlot: columnText(stmt, 1),
        personID: UUID(uuidString: columnText(stmt, 2)) ?? UUID(),
        kind: AssignmentKind(rawValue: columnText(stmt, 3)) ?? .auto,
        mode: optionalText(stmt, 4).flatMap(AutoMode.init(rawValue:)),
        modelID: optionalText(stmt, 5), runID: optionalText(stmt, 6),
        layoutHash: columnText(stmt, 7), stale: sqlite3_column_int(stmt, 8) != 0)
    }
  }

  public func slotState(_ id: UUID, slot: String) throws -> (version: Int, activeRunID: String?) {
    lock.lock()
    defer { lock.unlock() }
    return try slotStateLocked(id, slot: slot)
  }

  private func slotStateLocked(_ id: UUID, slot: String) throws -> (Int, String?) {
    try query(
      "SELECT state_version,active_run_id FROM slot_state WHERE recording_id=? AND speaker_slot=?",
      [.text(id.uuidString), .text(slot)]
    ) { (Int(sqlite3_column_int64($0, 0)), optionalText($0, 1)) }.first ?? (0, nil)
  }

  public func assignmentRows(person: UUID) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try countRows(person: person)
  }

  private func countRows(person: UUID?) throws -> Int {
    let (sql, values): (String, [SQLValue]) =
      person.map {
        ("SELECT count(*) FROM speaker_assignments WHERE person_id=?", [.text($0.uuidString)])
      }
      ?? ("SELECT count(*) FROM speaker_assignments", [])
    return try query(sql, values) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
  }

  public func assignmentRows() throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try countRows(person: nil)
  }

  public func recordingsLinked(to person: UUID) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try query(
      "SELECT count(DISTINCT recording_id) FROM speaker_assignments WHERE person_id=?",
      [.text(person.uuidString)]
    ) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
  }

  public func isBlocked(person: UUID) throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return try blocked(person)
  }

  private func blocked(_ person: UUID) throws -> Bool {
    try query(
      "SELECT 1 FROM purge_log WHERE scope='all' OR person_id=? OR target_person_id=? LIMIT 1",
      [.text(person.uuidString), .text(person.uuidString)]
    ) { _ in 1 }.first != nil
  }

  func record(_ stmt: OpaquePointer) -> PurgeRecord {
    PurgeRecord(
      id: UUID(uuidString: columnText(stmt, 0)) ?? UUID(),
      scope: PurgeScope(rawValue: columnText(stmt, 1)) ?? .person,
      personID: optionalText(stmt, 2).flatMap(UUID.init(uuidString:)),
      sampleID: optionalText(stmt, 3).flatMap(UUID.init(uuidString:)),
      targetPersonID: optionalText(stmt, 4).flatMap(UUID.init(uuidString:)),
      removeNames: sqlite3_column_int(stmt, 5) != 0, step: Int(sqlite3_column_int(stmt, 6)))
  }

  public func unfinishedPurges() throws -> [PurgeRecord] {
    lock.lock()
    defer { lock.unlock() }
    return try query(
      """
      SELECT id,scope,person_id,sample_id,target_person_id,remove_names,step
      FROM purge_log ORDER BY created_at,id
      """, [], record)
  }

  public func beginPurge(
    scope: PurgeScope, person: UUID?, sample: UUID? = nil, target: UUID? = nil,
    removeNames: Bool, expectedImpact: Int? = nil
  ) throws -> PurgeRecord {
    try traced("people_purge_begin", "scope=\(scope.rawValue)") {
      lock.lock()
      defer { lock.unlock() }
      return try transactional {
        let id = UUID()
        let candidate = PurgeRecord(
          id: id, scope: scope, personID: person, sampleID: sample, targetPersonID: target,
          removeNames: removeNames, step: 1)
        let open = try query(
          """
          SELECT id,scope,person_id,sample_id,target_person_id,remove_names,step FROM purge_log
          """, [], record)
        let covered = [person, target].compactMap { $0 }
        if open.contains(where: { row in
          scope == .all || row.scope == .all || covered.contains(where: row.affects)
        }) {
          throw VoiceLinkError.purgeOverlaps
        }
        if let expectedImpact, let person {
          let actual =
            scope == .merge
            ? try mergeContradictions(source: person, target: target ?? person)
            : try recordingsLinked(to: person)
          if actual > expectedImpact { throw VoiceDataError.impactChanged(actual) }
        }
        try run(
          """
          INSERT INTO purge_log(id,scope,person_id,sample_id,target_person_id,remove_names,step,created_at)
          VALUES(?,?,?,?,?,?,1,?)
          """,
          [
            .text(id.uuidString), .text(scope.rawValue),
            person.map { .text($0.uuidString) } ?? .null,
            sample.map { .text($0.uuidString) } ?? .null,
            target.map { .text($0.uuidString) } ?? .null, .int(removeNames ? 1 : 0), now(),
          ])
        return candidate
      }
    }
  }

  public func advancePurge(_ id: UUID, to step: Int) throws {
    lock.lock()
    defer { lock.unlock() }
    try run(
      "UPDATE purge_log SET step=? WHERE id=? AND step<?",
      [.int(step), .text(id.uuidString), .int(step)])
  }

  public func finishPurge(_ id: UUID) throws {
    lock.lock()
    defer { lock.unlock() }
    try run("DELETE FROM purge_log WHERE id=?", [.text(id.uuidString)])
  }

  private func requireSlot(_ id: UUID, _ slot: String, layoutHash: String) throws {
    guard let current = try currentLayoutHash(id) else { throw VoiceLinkError.recordingMissing }
    guard current == layoutHash else { throw VoiceLinkError.layoutMismatch }
    let exists = try query(
      "SELECT 1 FROM recording_segments WHERE recording_id=? AND speaker_id=? LIMIT 1",
      [.text(id.uuidString), .text(slot)], { _ in 1 }
    ).first
    guard exists != nil else { throw VoiceLinkError.slotMissing }
  }

  public func validateSlot(recording id: UUID, slot: String, layoutHash: String) throws {
    lock.lock()
    defer { lock.unlock() }
    try requireSlot(id, slot, layoutHash: layoutHash)
  }

  func touchSlot(_ id: UUID, _ slot: String) throws {
    try run(
      """
      INSERT INTO slot_state(recording_id,speaker_slot,state_version) VALUES(?,?,1)
      ON CONFLICT(recording_id,speaker_slot) DO UPDATE SET state_version=state_version+1
      """, [.text(id.uuidString), .text(slot)])
  }

  private func requireSuggestion(
    _ id: UUID, _ slot: String, person: UUID, runID: String, layoutHash: String
  ) throws {
    let shown = try query(
      """
      SELECT 1 FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND person_id=?
      AND kind='auto' AND run_id=? AND stale=0 AND layout_hash=? LIMIT 1
      """,
      [
        .text(id.uuidString), .text(slot), .text(person.uuidString), .text(runID),
        .text(layoutHash),
      ], { _ in 1 })
    guard !shown.isEmpty else { throw VoiceLinkError.resultRejected(.runSuperseded) }
  }

  public func assignManual(
    recording id: UUID, slot: String, person: UUID, layoutHash: String,
    suggestionRun: String? = nil, personEligible: () throws -> Bool = { true }
  ) throws {
    try traced("people_assign", "kind=manual_assign") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        if try blocked(person) { throw VoiceLinkError.blocked }
        guard try personEligible() else { throw VoiceLinkError.resultRejected(.personNotEligible) }
        try requireSlot(id, slot, layoutHash: layoutHash)
        if let suggestionRun {
          try requireSuggestion(
            id, slot, person: person, runID: suggestionRun, layoutHash: layoutHash)
        }
        let key: [SQLValue] = [.text(id.uuidString), .text(slot)]
        try run(
          "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND kind IN ('manual_assign','auto')",
          key)
        try run(
          "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND kind='manual_reject' AND person_id=?",
          key + [.text(person.uuidString)])
        try run(
          """
          INSERT INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,layout_hash,stale,created_at)
          VALUES(?,?,?,'manual_assign',?,0,?)
          """, key + [.text(person.uuidString), .text(layoutHash), now()])
        try touchSlot(id, slot)
      }
    }
  }

  public func rejectCandidate(
    recording id: UUID, slot: String, person: UUID, layoutHash: String,
    suggestionRun: String? = nil, personEligible: () throws -> Bool = { true }
  ) throws {
    try traced("people_assign", "kind=manual_reject") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        if try blocked(person) { throw VoiceLinkError.blocked }
        guard try personEligible() else { throw VoiceLinkError.resultRejected(.personNotEligible) }
        try requireSlot(id, slot, layoutHash: layoutHash)
        if let suggestionRun {
          try requireSuggestion(
            id, slot, person: person, runID: suggestionRun, layoutHash: layoutHash)
        }
        let key: [SQLValue] = [.text(id.uuidString), .text(slot), .text(person.uuidString)]
        try run(
          "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND person_id=? AND kind IN ('auto','manual_assign')",
          key)
        try run(
          """
          INSERT OR REPLACE INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,layout_hash,stale,created_at)
          VALUES(?,?,?,'manual_reject',?,0,?)
          """, key + [.text(layoutHash), now()])
        try touchSlot(id, slot)
      }
    }
  }

  public func resetSlot(recording id: UUID, slot: String, layoutHash: String) throws {
    try traced("people_assign", "kind=reset") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        try requireSlot(id, slot, layoutHash: layoutHash)
        try run(
          "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=?",
          [.text(id.uuidString), .text(slot)])
        try touchSlot(id, slot)
      }
    }
  }

  private func pendingKeys(_ id: UUID, _ slot: String, layoutHash: String) throws -> Set<String> {
    Set(
      try query(
        """
        SELECT kind,person_id FROM speaker_assignments
        WHERE recording_id=? AND speaker_slot=? AND kind IN ('manual_assign','manual_reject')
        AND (stale=1 OR layout_hash<>?)
        """, [.text(id.uuidString), .text(slot), .text(layoutHash)]
      ) { columnText($0, 0) + ":" + columnText($0, 1) })
  }

  public func confirmStaleAssignments(
    recording id: UUID, slot: String, layoutHash: String, expecting: Set<String>,
    person check: (UUID) throws -> PersonCheck
  ) throws {
    try traced("people_assign", "kind=confirm") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        try requireSlot(id, slot, layoutHash: layoutHash)
        guard try pendingKeys(id, slot, layoutHash: layoutHash) == expecting else {
          throw VoiceLinkError.resultRejected(.slotChanged)
        }
        var orphans: [String] = []
        for key in expecting {
          let person = String(key.split(separator: ":")[1])
          if let uuid = UUID(uuidString: person), try blocked(uuid) { throw VoiceLinkError.blocked }
          switch try UUID(uuidString: person).map(check) ?? .missing {
          case .eligible: break
          case .missing: orphans.append(person)
          case .refused: throw VoiceLinkError.resultRejected(.personNotEligible)
          }
        }
        for person in orphans {
          try run(
            "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND person_id=? AND kind IN ('manual_assign','manual_reject')",
            [.text(id.uuidString), .text(slot), .text(person)])
        }
        try run(
          """
          UPDATE speaker_assignments SET stale=0,layout_hash=?
          WHERE recording_id=? AND speaker_slot=? AND kind IN ('manual_assign','manual_reject')
          AND (stale=1 OR layout_hash<>?)
          """, [.text(layoutHash), .text(id.uuidString), .text(slot), .text(layoutHash)])
        try touchSlot(id, slot)
      }
    }
  }

  public func beginMatchingRun(
    recording id: UUID, slot: String, modelID: String, expectedLayoutHash: String? = nil,
    expectedAudioFile: String? = nil, expectedOwnVoiceAudioFile: String? = nil
  ) throws -> MatchingRun {
    try traced("people_match_begin", "op=begin") {
      lock.lock()
      defer { lock.unlock() }
      return try transactional {
        if try query("SELECT 1 FROM purge_log LIMIT 1", [], { _ in 1 }).first != nil {
          throw VoiceLinkError.blocked
        }
        guard let layout = try currentLayoutHash(id) else { throw VoiceLinkError.recordingMissing }
        if let expectedLayoutHash, expectedLayoutHash != layout {
          throw VoiceLinkError.layoutMismatch
        }
        let audio = try storedMeta(id)?.audioFile
        if let expectedAudioFile, expectedAudioFile != audio { throw VoiceLinkError.layoutMismatch }
        let ownVoiceAudio = try storedMeta(id)?.ownVoiceAudioFile
        if let expectedOwnVoiceAudioFile, expectedOwnVoiceAudioFile != ownVoiceAudio {
          throw VoiceLinkError.layoutMismatch
        }
        try requireSlot(id, slot, layoutHash: layout)
        let runID = UUID().uuidString
        try run(
          """
          INSERT INTO slot_state(recording_id,speaker_slot,state_version,active_run_id) VALUES(?,?,0,?)
          ON CONFLICT(recording_id,speaker_slot) DO UPDATE SET active_run_id=excluded.active_run_id
          """, [.text(id.uuidString), .text(slot), .text(runID)])
        let state = try slotStateLocked(id, slot: slot)
        return MatchingRun(
          runID: runID, recordingID: id, speakerSlot: slot, stateVersion: state.0,
          layoutHash: layout, audioFile: audio, ownVoiceAudioFile: ownVoiceAudio, modelID: modelID)
      }
    }
  }

  public func commitAutoResult(
    _ run: MatchingRun, person: UUID, mode: AutoMode, personEligible: () throws -> Bool
  ) throws {
    try traced("people_assign", "kind=auto") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        if try blocked(person) { throw VoiceLinkError.blocked }
        let state = try slotStateLocked(run.recordingID, slot: run.speakerSlot)
        guard state.1 == run.runID else { throw VoiceLinkError.resultRejected(.runSuperseded) }
        guard state.0 == run.stateVersion else { throw VoiceLinkError.resultRejected(.slotChanged) }
        guard try runInputsUnchanged(run) else {
          throw VoiceLinkError.resultRejected(.layoutChanged)
        }
        let key: [SQLValue] = [.text(run.recordingID.uuidString), .text(run.speakerSlot)]
        let manual = try query(
          """
          SELECT 1 FROM speaker_assignments WHERE recording_id=? AND speaker_slot=?
          AND stale=0 AND layout_hash=?
          AND (kind='manual_assign' OR (kind='manual_reject' AND person_id=?)) LIMIT 1
          """, key + [.text(run.layoutHash), .text(person.uuidString)], { _ in 1 })
        guard manual.isEmpty else { throw VoiceLinkError.resultRejected(.manualChoiceExists) }
        guard try personEligible() else { throw VoiceLinkError.resultRejected(.personNotEligible) }
        try self.run(
          "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND kind='auto'",
          key)
        try self.run(
          """
          INSERT INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,mode,model_id,run_id,layout_hash,stale,created_at)
          VALUES(?,?,?,'auto',?,?,?,?,0,?)
          """,
          key + [
            .text(person.uuidString), .text(mode.rawValue), .text(run.modelID),
            .text(run.runID), .text(run.layoutHash), now(),
          ])
      }
    }
  }

  private func runInputsUnchanged(_ run: MatchingRun) throws -> Bool {
    let meta = try storedMeta(run.recordingID)
    return try currentLayoutHash(run.recordingID) == run.layoutHash
      && meta?.audioFile == run.audioFile && meta?.ownVoiceAudioFile == run.ownVoiceAudioFile
  }

  @discardableResult
  public func renameSlot(
    _ run: MatchingRun, to newSlot: String, transcript: FileTranscript, expecting: FileTranscript
  ) throws -> String {
    try traced("people_assign", "kind=slot_rename") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        let state = try slotStateLocked(run.recordingID, slot: run.speakerSlot)
        guard state.1 == run.runID else { throw VoiceLinkError.resultRejected(.runSuperseded) }
        guard state.0 == run.stateVersion else { throw VoiceLinkError.resultRejected(.slotChanged) }
        guard try runInputsUnchanged(run) else {
          throw VoiceLinkError.resultRejected(.layoutChanged)
        }
        let manual = try query(
          """
          SELECT 1 FROM speaker_assignments WHERE recording_id=? AND speaker_slot=?
          AND kind IN ('manual_assign','manual_reject') LIMIT 1
          """, [.text(run.recordingID.uuidString), .text(run.speakerSlot)], { _ in 1 })
        guard manual.isEmpty else { throw VoiceLinkError.resultRejected(.manualChoiceExists) }
        guard
          Self.onlyRenamed(
            run.speakerSlot, to: newSlot, from: expecting.segments, into: transcript.segments)
        else { throw VoiceLinkError.resultRejected(.layoutChanged) }
        try replaceKeepingLinks(
          run.recordingID, transcript: transcript, expecting: expecting,
          renamedSlot: run.speakerSlot)
      }
      return SpeakerLayout.hash(of: transcript.segments)
    }
  }

  private static func onlyRenamed(
    _ slot: String, to newSlot: String, from old: [TranscriptSegment], into new: [TranscriptSegment]
  ) -> Bool {
    old.count == new.count
      && zip(old, new).allSatisfy { before, after in
        before.start == after.start && before.end == after.end
          && after.speakerID == (before.speakerID == slot ? newSlot : before.speakerID)
      }
  }

  func carryLinks(_ id: UUID, exceptRenamed slot: String, from old: String, to layout: String)
    throws
  {
    try run(
      "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=?",
      [.text(id.uuidString), .text(slot)])
    try run(
      "UPDATE speaker_assignments SET layout_hash=? WHERE recording_id=? AND stale=0 AND layout_hash=?",
      [.text(layout), .text(id.uuidString), .text(old)])
    try run(
      "UPDATE speaker_assignments SET stale=1 WHERE recording_id=? AND stale=0 AND layout_hash<>?",
      [.text(id.uuidString), .text(layout)])
    try run(
      "DELETE FROM slot_state WHERE recording_id=? AND speaker_slot=?",
      [.text(id.uuidString), .text(slot)])
  }

  public func clearAutoResult(_ run: MatchingRun) throws {
    try traced("people_assign", "kind=auto_clear") {
      lock.lock()
      defer { lock.unlock() }
      try transactional {
        let state = try slotStateLocked(run.recordingID, slot: run.speakerSlot)
        guard state.1 == run.runID else { throw VoiceLinkError.resultRejected(.runSuperseded) }
        guard state.0 == run.stateVersion else { throw VoiceLinkError.resultRejected(.slotChanged) }
        guard try runInputsUnchanged(run) else {
          throw VoiceLinkError.resultRejected(.layoutChanged)
        }
        try self.run(
          "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND kind='auto'",
          [.text(run.recordingID.uuidString), .text(run.speakerSlot)])
      }
    }
  }

  func hasVoiceRows(_ id: UUID) throws -> Bool {
    try query(
      """
      SELECT 1 FROM speaker_assignments WHERE recording_id=?
      UNION ALL SELECT 1 FROM slot_state WHERE recording_id=? LIMIT 1
      """, [.text(id.uuidString), .text(id.uuidString)], { _ in 1 }
    ).first != nil
  }

  func applyLayoutChange(_ id: UUID) throws {
    try run(
      "DELETE FROM speaker_assignments WHERE recording_id=? AND kind='auto'", [.text(id.uuidString)]
    )
    try run(
      "UPDATE speaker_assignments SET stale=1 WHERE recording_id=? AND stale=0",
      [.text(id.uuidString)])
    try run(
      "UPDATE slot_state SET state_version=state_version+1 WHERE recording_id=?",
      [.text(id.uuidString)])
  }

  public func removeAutoAndRejects(person: UUID?) throws {
    try traced("people_purge_step", "step=history_auto") {
      let (filter, values): (String, [SQLValue]) =
        person.map { (" AND person_id=?", [.text($0.uuidString)]) } ?? ("", [])
      let kinds = "kind IN ('auto','manual_reject')"
      let recordings = try withHistoryLock {
        try query(
          "SELECT DISTINCT recording_id FROM speaker_assignments WHERE \(kinds)" + filter, values
        ) { columnText($0, 0) }
      }
      for (index, recording) in recordings.enumerated() {
        try withHistoryLock {
          try transactional {
            let slots = try query(
              "SELECT DISTINCT speaker_slot FROM speaker_assignments WHERE recording_id=? AND \(kinds)"
                + filter, [.text(recording)] + values
            ) { columnText($0, 0) }
            try run(
              "DELETE FROM speaker_assignments WHERE recording_id=? AND \(kinds)" + filter,
              [.text(recording)] + values)
            if let id = UUID(uuidString: recording) {
              for slot in slots { try touchSlot(id, slot) }
            }
          }
        }
        try purgeStepHook?("auto", index)
      }
    }
  }

  func withHistoryLock<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }

  public func removeAutoAssignments(person: UUID) throws {
    try traced("people_purge_step", "step=history_auto_only") {
      lock.lock()
      defer { lock.unlock() }
      _ = try transactional {
        try run(
          "DELETE FROM speaker_assignments WHERE kind='auto' AND person_id=?",
          [.text(person.uuidString)])
      }
    }
  }

  public func unlinkManualAssignments(person: UUID?, names: [UUID: String]) throws {
    try traced("people_purge_step", "step=history_manual") {
      let (filter, values): (String, [SQLValue]) =
        person.map { (" AND person_id=?", [.text($0.uuidString)]) } ?? ("", [])
      let recordings = try withHistoryLock {
        try query(
          "SELECT DISTINCT recording_id FROM speaker_assignments WHERE kind='manual_assign'"
            + filter, values
        ) { columnText($0, 0) }
      }
      for (index, recording) in recordings.enumerated() {
        guard let id = UUID(uuidString: recording) else { continue }
        try withHistoryLock {
          try transactional {
            let rows = try query(
              """
              SELECT speaker_slot,person_id,layout_hash,stale FROM speaker_assignments
              WHERE recording_id=? AND kind='manual_assign'
              """ + filter, [.text(recording)] + values
            ) {
              (
                columnText($0, 0), columnText($0, 1), columnText($0, 2),
                sqlite3_column_int($0, 3) != 0
              )
            }
            let current = try currentLayoutHash(id)
            var meta = try storedMeta(id)
            var metaChanged = false
            for (slot, owner, layout, stale) in rows {
              let typed = (meta?.speakerNames[slot] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
              if let name = UUID(uuidString: owner).flatMap({ names[$0] }), meta != nil, !stale,
                layout == current, typed.isEmpty
              {
                meta?.speakerNames[slot] = name
                metaChanged = true
              }
              try touchSlot(id, slot)
            }
            try run(
              "DELETE FROM speaker_assignments WHERE recording_id=? AND kind='manual_assign'"
                + filter,
              [.text(recording)] + values)
            if metaChanged, let meta {
              let update = try statement("UPDATE recordings SET meta=? WHERE id=?")
              defer { sqlite3_finalize(update) }
              blob(try encoder.encode(meta), at: 1, in: update)
              text(recording, at: 2, in: update)
              try changed(update)
            }
          }
        }
        try purgeStepHook?("unlink", index)
      }
    }
  }

  public func mergeAssignments(source: UUID, target: UUID) throws -> MergeOutcome {
    try traced("people_purge_step", "step=history_merge") {
      let recordings = try withHistoryLock {
        try query(
          """
          SELECT DISTINCT recording_id FROM speaker_assignments
          WHERE person_id=? AND kind IN ('manual_assign','manual_reject')
          """, [.text(source.uuidString)]
        ) { columnText($0, 0) }
      }
      var contradictions = 0
      for (index, recording) in recordings.enumerated() {
        contradictions += try withHistoryLock {
          try transactional { try mergeRecording(recording, source: source, target: target) }
        }
        try purgeStepHook?("merge", index)
      }
      try withHistoryLock {
        try transactional {
          try run(
            "DELETE FROM speaker_assignments WHERE kind='auto' AND person_id=?",
            [.text(source.uuidString)])
        }
      }
      return MergeOutcome(contradictions: contradictions)
    }
  }

  private func mergeRecording(_ recording: String, source: UUID, target: UUID) throws -> Int {
    let rows = try query(
      """
      SELECT speaker_slot,kind FROM speaker_assignments
      WHERE recording_id=? AND person_id=? AND kind IN ('manual_assign','manual_reject')
      """, [.text(recording), .text(source.uuidString)]
    ) { (columnText($0, 0), columnText($0, 1)) }
    var contradictions = 0
    for (slot, kind) in rows {
      let key: [SQLValue] = [.text(recording), .text(slot)]
      let targetRows = try query(
        "SELECT kind FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND person_id=?",
        key + [.text(target.uuidString)]
      ) { columnText($0, 0) }
      let sourceRow = key + [.text(source.uuidString), .text(kind)]
      let sourceWhere = "recording_id=? AND speaker_slot=? AND person_id=? AND kind=?"
      if kind == "manual_assign" {
        if targetRows.contains("manual_reject") {
          contradictions += 1
          try run("DELETE FROM speaker_assignments WHERE " + sourceWhere, sourceRow)
          try run(
            "DELETE FROM speaker_assignments WHERE recording_id=? AND speaker_slot=? AND person_id=? AND kind='manual_reject'",
            key + [.text(target.uuidString)])
        } else {
          try run(
            "UPDATE speaker_assignments SET person_id=? WHERE " + sourceWhere,
            [.text(target.uuidString)] + sourceRow)
        }
      } else if targetRows.contains("manual_assign") || targetRows.contains("manual_reject") {
        try run("DELETE FROM speaker_assignments WHERE " + sourceWhere, sourceRow)
      } else {
        try run(
          "UPDATE speaker_assignments SET person_id=? WHERE " + sourceWhere,
          [.text(target.uuidString)] + sourceRow)
      }
      if let id = UUID(uuidString: recording) { try touchSlot(id, slot) }
    }
    return contradictions
  }

  public func mergeContradictions(source: UUID, target: UUID) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try query(
      """
      SELECT count(*) FROM speaker_assignments a JOIN speaker_assignments r
      ON r.recording_id=a.recording_id AND r.speaker_slot=a.speaker_slot
      WHERE a.person_id=? AND a.kind='manual_assign' AND r.person_id=? AND r.kind='manual_reject'
      """, [.text(source.uuidString), .text(target.uuidString)]
    ) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
  }

  public func removeOrphanedAssignments(isKnown: (UUID) throws -> Bool) throws
    -> ReconcileOutcome
  {
    try traced("people_reconcile", "scope=history") {
      lock.lock()
      defer { lock.unlock() }
      return try transactional {
        let rows = try query(
          "SELECT DISTINCT person_id FROM speaker_assignments", []
        ) { columnText($0, 0) }
        var autoRemoved = 0
        var linksRemoved = 0
        for raw in rows {
          if let person = UUID(uuidString: raw), try blocked(person) || isKnown(person) { continue }
          autoRemoved += try run(
            "DELETE FROM speaker_assignments WHERE person_id=? AND kind='auto'", [.text(raw)])
          linksRemoved += try run(
            "DELETE FROM speaker_assignments WHERE person_id=? AND kind!='auto'", [.text(raw)])
        }
        return ReconcileOutcome(autoRemoved: autoRemoved, linksRemoved: linksRemoved)
      }
    }
  }
}
