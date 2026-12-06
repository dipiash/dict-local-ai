import Foundation

#if os(macOS)
  import CSQLite

  public enum PeopleJournalMode: Sendable {
    case wal, delete
  }

  public enum PeopleStoreError: Error, Equatable, Sendable, LocalizedError {
    case busy
    case corrupt
    case unsupportedVersion(Int)
    case notFound
    case dimensionMismatch
    case invalid(String)
    case keyAbsent, keyDenied, keyUnavailable
    case decryptionFailed
    case storage(code: Int32)
    case replaced

    public var errorDescription: String? {
      switch self {
      case .busy: return "The people database is busy. Try again."
      case .corrupt: return "The people database is damaged and was not used."
      case .unsupportedVersion(let version): return "Unsupported people schema \(version)."
      case .notFound: return "The person or sample does not exist."
      case .dimensionMismatch: return "The vector size does not match the model."
      case .invalid(let reason): return "Invalid value: \(reason)."
      case .keyAbsent: return "The voice key is missing."
      case .keyDenied: return "Access to the voice key was denied."
      case .keyUnavailable: return "The voice key is not available now."
      case .decryptionFailed: return "A voice sample could not be decrypted."
      case .storage(let code): return "People database error \(code)."
      case .replaced: return "The people database was replaced. Open it again."
      }
    }

    public var isRetryable: Bool { self == .busy || self == .keyUnavailable || self == .replaced }
  }

  public enum EmbeddingModelStatus: String, Sendable {
    case active, retired
  }

  public struct EmbeddingModelRecord: Equatable, Sendable {
    public var modelID: String
    public var family: String
    public var revision: String
    public var weightsSHA256: String
    public var dimension: Int
    public var frontendHash: String
    public var runtime: String
    public var status: EmbeddingModelStatus

    public init(
      modelID: String, family: String, revision: String, weightsSHA256: String, dimension: Int,
      frontendHash: String, runtime: String, status: EmbeddingModelStatus = .active
    ) {
      self.modelID = modelID
      self.family = family
      self.revision = revision
      self.weightsSHA256 = weightsSHA256
      self.dimension = dimension
      self.frontendHash = frontendHash
      self.runtime = runtime
      self.status = status
    }
  }

  public struct PersonRecord: Equatable, Sendable {
    public let id: UUID
    public let displayName: String
    public let isSelf: Bool
    public let selfVerifiedAt: Date?
    public let selfVerifiedModelID: String?
    public let selfVerifiedSetVersion: Int?
    public let enabled: Bool
    public let generation: Int
    public let sampleSetVersion: Int
    public let createdAt: Date
    public let updatedAt: Date
  }

  public enum SampleSource: String, Sendable {
    case microphone
    case fileRange = "file_range"
    case historyTurns = "history_turns"
  }

  public enum ConsentSubject: String, Sendable {
    case selfPerson = "self"
    case otherAttested = "other_attested"
  }

  public struct ConsentStatement: Equatable, Sendable {
    public let statementVersion: String
    public let locale: String
    public let subject: ConsentSubject
    public let scope: String

    public init(statementVersion: String, locale: String, subject: ConsentSubject, scope: String) {
      self.statementVersion = statementVersion
      self.locale = locale
      self.subject = subject
      self.scope = scope
    }
  }

  public struct VoiceSampleRecord: Equatable, Sendable {
    public let id: UUID
    public let personID: UUID
    public let modelID: String
    public let dim: Int
    public let keyID: String
    public let netSpeechSeconds: Double
    public let qualityFlags: Int
    public let source: SampleSource
    public let consentID: UUID
    public let createdAt: Date
  }

  public final class PeopleStore: @unchecked Sendable {
    public static let schemaVersion = 1
    public static let databaseName = "people.sqlite3"
    public static let currentKeyID = "voice-key-1"

    public let directory: URL
    var databaseURL: URL { directory.appendingPathComponent(Self.databaseName) }
    private let keyProvider: any VoiceKeyProvider
    private let sealer: any VoiceSampleSealer
    private let onEvent: @Sendable (String, String) -> Void
    private let lock = NSRecursiveLock()
    private var database: OpaquePointer?
    private var fileIdentity: (device: Int64, inode: UInt64)?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    public var beforeCommit: (@Sendable () -> Void)?
    public var afterCommit: (@Sendable () -> Void)?
    private let writeGuard: (@Sendable (UUID?) throws -> Void)?
    private let busyTimeoutMillis: Int

    private func gated<T>(person: UUID?, _ body: () throws -> T) throws -> T {
      try PurgeLock.shared(
        for: directory, timeoutMillis: busyTimeoutMillis, check: { try writeGuard?(person) }, body)
    }

    public init(
      directory: URL, keyProvider: any VoiceKeyProvider, sealer: any VoiceSampleSealer,
      journalMode: PeopleJournalMode = .wal,
      busyTimeoutMillis: Int = 5_000,
      onEvent: @escaping @Sendable (String, String) -> Void = { _, _ in },
      writeGuard: (@Sendable (UUID?) throws -> Void)? = nil,
      createIfMissing: Bool = true
    ) throws {
      self.directory = directory
      self.keyProvider = keyProvider
      self.sealer = sealer
      self.onEvent = onEvent
      self.writeGuard = writeGuard
      self.busyTimeoutMillis = busyTimeoutMillis
      try PurgeLock.shared(
        for: directory, timeoutMillis: busyTimeoutMillis, check: { try writeGuard?(nil) },
        {
          if !createIfMissing, !FileManager.default.fileExists(atPath: directory.path) {
            throw PeopleStoreError.notFound
          }
          try openDatabase(journalMode: journalMode, busyTimeoutMillis: busyTimeoutMillis)
        })
    }

    private func openDatabase(journalMode: PeopleJournalMode, busyTimeoutMillis: Int) throws {
      try PeopleDirectory.prepare(directory)
      try PeopleDirectory.harden(directory)
      var pointer: OpaquePointer?
      let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
      let path = directory.appendingPathComponent(Self.databaseName).path
      if !FileManager.default.fileExists(atPath: path) {
        try PeopleDirectory.createPrivateFile(URL(fileURLWithPath: path))
      }
      guard sqlite3_open_v2(path, &pointer, flags, nil) == SQLITE_OK, let pointer else {
        sqlite3_close(pointer)
        throw PeopleStoreError.storage(code: -1)
      }
      database = pointer
      do {
        try execute("PRAGMA busy_timeout=\(busyTimeoutMillis)")
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA secure_delete=ON")
        try execute("PRAGMA journal_mode=\(journalMode == .wal ? "WAL" : "DELETE")")
        try execute("PRAGMA synchronous=FULL")
        try prepareSchema()
        try execute("CREATE TABLE IF NOT EXISTS purge_steps (op_id TEXT PRIMARY KEY)")
        try PeopleDirectory.harden(directory)
        fileIdentity = currentIdentity()
        onEvent(
          "people_open_ok",
          "schema=\(Self.schemaVersion) journal=\(journalMode == .wal ? "wal" : "delete")")
      } catch {
        onEvent("people_open_failed", "error_type=\(type(of: error))")
        sqlite3_close(pointer)
        database = nil
        throw error
      }
    }

    deinit { close() }

    public func close() {
      lock.lock()
      defer { lock.unlock() }
      if let database { sqlite3_close(database) }
      database = nil
    }

    private func fail() -> PeopleStoreError {
      guard let database else { return .storage(code: -1) }
      let code = sqlite3_extended_errcode(database)
      switch code & 0xFF {
      case SQLITE_BUSY, SQLITE_LOCKED: return .busy
      case SQLITE_CORRUPT, SQLITE_NOTADB: return .corrupt
      default: return .storage(code: code)
      }
    }

    private func execute(_ sql: String) throws {
      guard let database, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw fail()
      }
    }

    private func statement(_ sql: String) throws -> OpaquePointer {
      var stmt: OpaquePointer?
      guard let database, sqlite3_prepare_v2(database, sql, -1, &stmt, nil) == SQLITE_OK, let stmt
      else { throw fail() }
      return stmt
    }

    private enum Value {
      case text(String)
      case int(Int)
      case double(Double)
      case blob(Data)
      case null
    }

    private func bind(_ values: [Value], to stmt: OpaquePointer) {
      for (offset, value) in values.enumerated() {
        let index = Int32(offset + 1)
        switch value {
        case .text(let string):
          _ = string.withCString { sqlite3_bind_text(stmt, index, $0, -1, Self.transient) }
        case .int(let number): sqlite3_bind_int64(stmt, index, Int64(number))
        case .double(let number): sqlite3_bind_double(stmt, index, number)
        case .blob(let data):
          _ = data.withUnsafeBytes {
            sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), Self.transient)
          }
        case .null: sqlite3_bind_null(stmt, index)
        }
      }
    }

    @discardableResult
    private func run(_ sql: String, _ values: [Value] = []) throws -> Int {
      let stmt = try statement(sql)
      defer { sqlite3_finalize(stmt) }
      bind(values, to: stmt)
      guard sqlite3_step(stmt) == SQLITE_DONE, let database else { throw fail() }
      return Int(sqlite3_changes(database))
    }

    private func query<T>(
      _ sql: String, _ values: [Value] = [], _ read: (OpaquePointer) throws -> T
    )
      throws -> [T]
    {
      let stmt = try statement(sql)
      defer { sqlite3_finalize(stmt) }
      bind(values, to: stmt)
      var result: [T] = []
      while true {
        let code = sqlite3_step(stmt)
        if code == SQLITE_DONE { return result }
        guard code == SQLITE_ROW else { throw fail() }
        result.append(try read(stmt))
      }
    }

    private func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
      sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
    }

    private func optionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
      sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : text(stmt, index)
    }

    private func data(_ stmt: OpaquePointer, _ index: Int32) -> Data {
      let count = Int(sqlite3_column_bytes(stmt, index))
      guard count > 0, let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
      return Data(bytes: bytes, count: count)
    }

    private func currentIdentity() -> (device: Int64, inode: UInt64)? {
      var info = stat()
      guard stat(databaseURL.path, &info) == 0 else { return nil }
      return (Int64(info.st_dev), UInt64(info.st_ino))
    }

    public var isCurrent: Bool {
      guard let fileIdentity, let now = currentIdentity() else { return false }
      return fileIdentity == now
    }

    private func transactional<T>(_ operation: () throws -> T) throws -> T {
      if fileIdentity != nil, !isCurrent { throw PeopleStoreError.replaced }
      try execute("BEGIN IMMEDIATE")
      do {
        let result = try operation()
        beforeCommit?()
        try PeopleDirectory.harden(directory)
        try execute("COMMIT")
        afterCommit?()
        do { try PeopleDirectory.harden(directory) } catch {
          onEvent("people_permission_failed", "error_type=\(type(of: error))")
        }
        return result
      } catch {
        try? execute("ROLLBACK")
        throw error
      }
    }

    private func traced<T>(_ operation: String, person: UUID? = nil, body: () throws -> T) throws
      -> T
    {
      try gated(person: person) {
        lock.lock()
        defer { lock.unlock() }
        if fileIdentity != nil, !isCurrent { throw PeopleStoreError.replaced }
        return try tracedBody(operation, body)
      }
    }

    private func tracedBody<T>(_ operation: String, _ body: () throws -> T) throws -> T {
      let start = ProcessInfo.processInfo.systemUptime
      do {
        let result = try body()
        let millis = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        onEvent("people_\(operation)_ok", "ms=\(millis)")
        return result
      } catch {
        let millis = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        let code = database.map { sqlite3_extended_errcode($0) } ?? -1
        onEvent(
          "people_\(operation)_failed",
          "ms=\(millis) sqlite_code=\(code) error_type=\(type(of: error))")
        throw error
      }
    }

    private func prepareSchema() throws {
      let version = try query("PRAGMA user_version") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
      guard version <= Self.schemaVersion else {
        throw PeopleStoreError.unsupportedVersion(version)
      }
      let tables = try query("SELECT name FROM sqlite_master WHERE type='table'") { text($0, 0) }
      let expected: Set<String> = ["people", "embedding_models", "consents", "voice_samples"]
      if version == 0 {
        guard tables.isEmpty else { throw PeopleStoreError.corrupt }
        try transactional {
          try createTables()
          try execute("PRAGMA user_version=\(Self.schemaVersion)")
        }
      } else if !expected.isSubset(of: Set(tables)) {
        throw PeopleStoreError.corrupt
      }
      let check = try query("PRAGMA quick_check") { text($0, 0) }
      guard check == ["ok"] else { throw PeopleStoreError.corrupt }
    }

    private func createTables() throws {
      try execute(
        """
        CREATE TABLE people (
          id TEXT PRIMARY KEY,
          display_name TEXT NOT NULL,
          is_self INTEGER NOT NULL DEFAULT 0 CHECK(is_self IN (0,1)),
          self_verified_at REAL,
          self_verified_model_id TEXT,
          self_verified_set_version INTEGER,
          enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
          generation INTEGER NOT NULL DEFAULT 0,
          sample_set_version INTEGER NOT NULL DEFAULT 0,
          created_at REAL NOT NULL,
          updated_at REAL NOT NULL
        )
        """)
      try execute("CREATE UNIQUE INDEX idx_people_self ON people(is_self) WHERE is_self = 1")
      try execute(
        """
        CREATE TABLE embedding_models (
          model_id TEXT PRIMARY KEY,
          family TEXT NOT NULL,
          revision TEXT NOT NULL,
          weights_sha256 TEXT NOT NULL,
          dimension INTEGER NOT NULL CHECK(dimension > 0),
          frontend_hash TEXT NOT NULL,
          runtime TEXT NOT NULL,
          status TEXT NOT NULL CHECK(status IN ('active','retired'))
        )
        """)
      try execute(
        """
        CREATE TABLE consents (
          id TEXT PRIMARY KEY,
          person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
          statement_version TEXT NOT NULL,
          locale TEXT NOT NULL,
          subject_kind TEXT NOT NULL CHECK(subject_kind IN ('self','other_attested')),
          given_at REAL NOT NULL,
          scope TEXT NOT NULL
        )
        """)
      try execute(
        """
        CREATE TABLE voice_samples (
          id TEXT PRIMARY KEY,
          person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
          model_id TEXT NOT NULL REFERENCES embedding_models(model_id),
          dim INTEGER NOT NULL CHECK(dim > 0),
          nonce BLOB NOT NULL,
          ciphertext BLOB NOT NULL,
          key_id TEXT NOT NULL,
          net_speech_seconds REAL NOT NULL,
          quality_flags INTEGER NOT NULL DEFAULT 0,
          source_kind TEXT NOT NULL CHECK(source_kind IN ('microphone','file_range','history_turns')),
          consent_id TEXT NOT NULL UNIQUE REFERENCES consents(id),
          created_at REAL NOT NULL
        )
        """)
      try execute("CREATE INDEX idx_samples_person ON voice_samples(person_id)")
      try execute(
        """
        CREATE TRIGGER voice_samples_dim BEFORE INSERT ON voice_samples
        WHEN NEW.dim != (SELECT dimension FROM embedding_models WHERE model_id = NEW.model_id)
        BEGIN SELECT RAISE(ABORT, 'dim differs from the model dimension'); END
        """)
    }

    public func userVersion() throws -> Int {
      lock.lock()
      defer { lock.unlock() }
      return try query("PRAGMA user_version") { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    public func registerModel(_ model: EmbeddingModelRecord) throws {
      guard !model.modelID.isEmpty, !model.modelID.contains("|") else {
        throw PeopleStoreError.invalid("model_id")
      }
      guard model.dimension > 0 else { throw PeopleStoreError.invalid("dimension") }
      try traced("model_register") {
        lock.lock()
        defer { lock.unlock() }
        try transactional {
          if let known = try models().first(where: { $0.modelID == model.modelID }) {
            var current = model
            current.status = known.status
            guard current == known else { throw PeopleStoreError.invalid("model_id is registered") }
            return
          }
          try run(
            "INSERT INTO embedding_models VALUES(?,?,?,?,?,?,?,?)",
            [
              .text(model.modelID), .text(model.family), .text(model.revision),
              .text(model.weightsSHA256), .int(model.dimension), .text(model.frontendHash),
              .text(model.runtime), .text(model.status.rawValue),
            ])
        }
      }
    }

    public func models() throws -> [EmbeddingModelRecord] {
      lock.lock()
      defer { lock.unlock() }
      return try query(
        """
        SELECT model_id,family,revision,weights_sha256,dimension,frontend_hash,runtime,status
        FROM embedding_models ORDER BY model_id
        """
      ) {
        EmbeddingModelRecord(
          modelID: text($0, 0), family: text($0, 1), revision: text($0, 2),
          weightsSHA256: text($0, 3), dimension: Int(sqlite3_column_int64($0, 4)),
          frontendHash: text($0, 5), runtime: text($0, 6),
          status: EmbeddingModelStatus(rawValue: text($0, 7)) ?? .retired)
      }
    }

    public func setModelStatus(_ modelID: String, _ status: EmbeddingModelStatus) throws {
      try traced("model_status") {
        lock.lock()
        defer { lock.unlock() }
        let changed = try transactional {
          try run(
            "UPDATE embedding_models SET status=? WHERE model_id=?",
            [.text(status.rawValue), .text(modelID)])
        }
        guard changed > 0 else { throw PeopleStoreError.notFound }
      }
    }

    private func person(_ stmt: OpaquePointer) -> PersonRecord {
      PersonRecord(
        id: UUID(uuidString: text(stmt, 0)) ?? UUID(), displayName: text(stmt, 1),
        isSelf: sqlite3_column_int(stmt, 2) != 0,
        selfVerifiedAt: sqlite3_column_type(stmt, 3) == SQLITE_NULL
          ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
        selfVerifiedModelID: optionalText(stmt, 4),
        selfVerifiedSetVersion: sqlite3_column_type(stmt, 5) == SQLITE_NULL
          ? nil : Int(sqlite3_column_int64(stmt, 5)),
        enabled: sqlite3_column_int(stmt, 6) != 0, generation: Int(sqlite3_column_int64(stmt, 7)),
        sampleSetVersion: Int(sqlite3_column_int64(stmt, 8)),
        createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
        updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10)))
    }

    private static let personColumns =
      """
      id,display_name,is_self,self_verified_at,self_verified_model_id,self_verified_set_version,
      enabled,generation,sample_set_version,created_at,updated_at
      """

    @discardableResult
    public func createPerson(name: String, isSelf: Bool = false, now: Date = Date()) throws
      -> PersonRecord
    {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw PeopleStoreError.invalid("display_name") }
      let id = UUID()
      try traced("person_create") {
        lock.lock()
        defer { lock.unlock() }
        try transactional {
          try run(
            """
            INSERT INTO people(id,display_name,is_self,enabled,generation,sample_set_version,created_at,updated_at)
            VALUES(?,?,?,1,0,0,?,?)
            """,
            [
              .text(id.uuidString), .text(trimmed), .int(isSelf ? 1 : 0),
              .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970),
            ])
        }
      }
      guard let created = try person(id: id) else { throw PeopleStoreError.notFound }
      return created
    }

    public func person(id: UUID) throws -> PersonRecord? {
      lock.lock()
      defer { lock.unlock() }
      return try query(
        "SELECT \(Self.personColumns) FROM people WHERE id=?", [.text(id.uuidString)], person
      ).first
    }

    public func people() throws -> [PersonRecord] {
      lock.lock()
      defer { lock.unlock() }
      return try query(
        "SELECT \(Self.personColumns) FROM people ORDER BY display_name,id", [], person)
    }

    public func rename(_ id: UUID, to name: String, now: Date = Date()) throws {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw PeopleStoreError.invalid("display_name") }
      try update(id, "display_name=?", [.text(trimmed)], now: now)
    }

    public func setEnabled(_ id: UUID, _ enabled: Bool, now: Date = Date()) throws {
      try update(id, "enabled=?", [.int(enabled ? 1 : 0)], now: now)
    }

    private func update(_ id: UUID, _ assignment: String, _ values: [Value], now: Date) throws {
      try traced("person_update", person: id) {
        lock.lock()
        defer { lock.unlock() }
        let changed = try transactional {
          try run(
            "UPDATE people SET \(assignment),updated_at=? WHERE id=?",
            values + [.double(now.timeIntervalSince1970), .text(id.uuidString)])
        }
        guard changed > 0 else { throw PeopleStoreError.notFound }
      }
    }

    public func markSelfVerified(_ id: UUID, modelID: String, now: Date = Date()) throws {
      try traced("self_verify", person: id) {
        lock.lock()
        defer { lock.unlock() }
        try transactional {
          guard let record = try person(id: id), record.isSelf else {
            throw PeopleStoreError.notFound
          }
          try run(
            """
            UPDATE people SET self_verified_at=?,self_verified_model_id=?,self_verified_set_version=?,updated_at=?
            WHERE id=?
            """,
            [
              .double(now.timeIntervalSince1970), .text(modelID), .int(record.sampleSetVersion),
              .double(now.timeIntervalSince1970), .text(id.uuidString),
            ])
        }
      }
    }

    public func hasAnySamples() throws -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return try query("SELECT 1 FROM voice_samples LIMIT 1") { _ in 1 }.first != nil
    }

    private func writingKey() throws -> Data {
      switch keyProvider.lookup(keyID: Self.currentKeyID) {
      case .found(let key): return key
      case .denied: throw PeopleStoreError.keyDenied
      case .unavailable: throw PeopleStoreError.keyUnavailable
      case .absent:
        guard try !hasAnySamples() else { throw PeopleStoreError.keyAbsent }
        do { return try keyProvider.create(keyID: Self.currentKeyID) } catch VoiceKeyError.denied {
          throw PeopleStoreError.keyDenied
        } catch VoiceKeyError.unavailable {
          throw PeopleStoreError.keyUnavailable
        } catch {
          return try readingKey(Self.currentKeyID)
        }
      }
    }

    private func readingKey(_ keyID: String) throws -> Data {
      switch keyProvider.lookup(keyID: keyID) {
      case .found(let key): return key
      case .absent: throw PeopleStoreError.keyAbsent
      case .denied: throw PeopleStoreError.keyDenied
      case .unavailable: throw PeopleStoreError.keyUnavailable
      }
    }

    @discardableResult
    func addSample(
      person personID: UUID, modelID: String, vector: [Float], netSpeechSeconds: Double,
      qualityFlags: Int = 0, source: SampleSource, consent: ConsentStatement, now: Date = Date()
    ) throws -> VoiceSampleRecord {
      guard !consent.statementVersion.isEmpty, !consent.locale.isEmpty, !consent.scope.isEmpty
      else {
        throw PeopleStoreError.invalid("consent")
      }
      guard netSpeechSeconds.isFinite, netSpeechSeconds >= 0, vector.allSatisfy(\.isFinite) else {
        throw PeopleStoreError.invalid("sample")
      }
      return try traced("sample_add", person: personID) {
        lock.lock()
        defer { lock.unlock() }
        guard let model = try models().first(where: { $0.modelID == modelID }) else {
          throw PeopleStoreError.notFound
        }
        guard model.status == .active else { throw PeopleStoreError.invalid("model is retired") }
        guard vector.count == model.dimension else { throw PeopleStoreError.dimensionMismatch }
        guard try person(id: personID) != nil else { throw PeopleStoreError.notFound }
        let key = try writingKey()
        let sampleID = UUID()
        let consentID = UUID()
        let sealed = try sealer.seal(
          VoiceSampleCoding.bytes(vector), key: key,
          aad: VoiceSampleCoding.aad(
            person: personID, sample: sampleID, model: modelID, dim: vector.count,
            keyID: Self.currentKeyID))
        try transactional {
          let stamp = Value.double(now.timeIntervalSince1970)
          try run(
            "INSERT INTO consents VALUES(?,?,?,?,?,?,?)",
            [
              .text(consentID.uuidString), .text(personID.uuidString),
              .text(consent.statementVersion), .text(consent.locale),
              .text(consent.subject.rawValue), stamp, .text(consent.scope),
            ])
          try run(
            "INSERT INTO voice_samples VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            [
              .text(sampleID.uuidString), .text(personID.uuidString), .text(modelID),
              .int(vector.count), .blob(sealed.nonce), .blob(sealed.ciphertext),
              .text(Self.currentKeyID), .double(netSpeechSeconds), .int(qualityFlags),
              .text(source.rawValue), .text(consentID.uuidString), stamp,
            ])
          try touchSampleSet(personID, now: now, bumpGeneration: false)
        }
        return VoiceSampleRecord(
          id: sampleID, personID: personID, modelID: modelID, dim: vector.count,
          keyID: Self.currentKeyID, netSpeechSeconds: netSpeechSeconds, qualityFlags: qualityFlags,
          source: source, consentID: consentID, createdAt: now)
      }
    }

    private func touchSampleSet(_ person: UUID, now: Date, bumpGeneration: Bool) throws {
      try run(
        """
        UPDATE people SET sample_set_version=sample_set_version+1,
          generation=generation+?,
          self_verified_at=NULL,self_verified_model_id=NULL,self_verified_set_version=NULL,
          updated_at=? WHERE id=?
        """,
        [
          .int(bumpGeneration ? 1 : 0), .double(now.timeIntervalSince1970),
          .text(person.uuidString),
        ])
    }

    public func samples(of person: UUID) throws -> [VoiceSampleRecord] {
      lock.lock()
      defer { lock.unlock() }
      return try query(
        """
        SELECT id,person_id,model_id,dim,key_id,net_speech_seconds,quality_flags,source_kind,
          consent_id,created_at FROM voice_samples WHERE person_id=? ORDER BY created_at,id
        """, [.text(person.uuidString)]
      ) {
        VoiceSampleRecord(
          id: UUID(uuidString: text($0, 0)) ?? UUID(),
          personID: UUID(uuidString: text($0, 1)) ?? UUID(), modelID: text($0, 2),
          dim: Int(sqlite3_column_int64($0, 3)), keyID: text($0, 4),
          netSpeechSeconds: sqlite3_column_double($0, 5),
          qualityFlags: Int(sqlite3_column_int64($0, 6)),
          source: SampleSource(rawValue: text($0, 7)) ?? .microphone,
          consentID: UUID(uuidString: text($0, 8)) ?? UUID(),
          createdAt: Date(timeIntervalSince1970: sqlite3_column_double($0, 9)))
      }
    }

    public func consent(for sample: UUID) throws -> (statement: ConsentStatement, givenAt: Date)? {
      lock.lock()
      defer { lock.unlock() }
      return try query(
        """
        SELECT c.statement_version,c.locale,c.subject_kind,c.scope,c.given_at FROM consents c
        JOIN voice_samples s ON s.consent_id=c.id WHERE s.id=?
        """, [.text(sample.uuidString)]
      ) {
        (
          ConsentStatement(
            statementVersion: text($0, 0), locale: text($0, 1),
            subject: ConsentSubject(rawValue: text($0, 2)) ?? .otherAttested, scope: text($0, 3)),
          Date(timeIntervalSince1970: sqlite3_column_double($0, 4))
        )
      }.first
    }

    public func vector(of sample: UUID) throws -> [Float] {
      lock.lock()
      defer { lock.unlock() }
      guard
        let row = try query(
          "SELECT person_id,model_id,dim,nonce,ciphertext,key_id FROM voice_samples WHERE id=?",
          [.text(sample.uuidString)],
          {
            (
              self.text($0, 0), self.text($0, 1), Int(sqlite3_column_int64($0, 2)),
              self.data($0, 3), self.data($0, 4), self.text($0, 5)
            )
          }
        ).first, let person = UUID(uuidString: row.0)
      else { throw PeopleStoreError.notFound }
      let key = try readingKey(row.5)
      let plain: Data
      do {
        plain = try sealer.open(
          nonce: row.3, ciphertext: row.4, key: key,
          aad: VoiceSampleCoding.aad(
            person: person, sample: sample, model: row.1, dim: row.2, keyID: row.5))
      } catch {
        throw PeopleStoreError.decryptionFailed
      }
      guard let vector = VoiceSampleCoding.vector(plain), vector.count == row.2 else {
        throw PeopleStoreError.decryptionFailed
      }
      return vector
    }

    public func owner(of sample: UUID) throws -> UUID? {
      lock.lock()
      defer { lock.unlock() }
      return try query("SELECT person_id FROM voice_samples WHERE id=?", [.text(sample.uuidString)])
      {
        UUID(uuidString: self.text($0, 0))
      }.first ?? nil
    }

    public func lockForPurge(_ id: UUID, operation: UUID, now: Date = Date()) throws {
      try traced("purge_lock") {
        lock.lock()
        defer { lock.unlock() }
        try transactional {
          let first = try run(
            "INSERT OR IGNORE INTO purge_steps(op_id) VALUES(?)", [.text(operation.uuidString)])
          guard first == 1 else { return }
          try run(
            "UPDATE people SET enabled=0,generation=generation+1,updated_at=? WHERE id=?",
            [.double(now.timeIntervalSince1970), .text(id.uuidString)])
        }
      }
    }

    @discardableResult
    public func removeSample(_ sample: UUID, now: Date = Date()) throws -> Bool {
      try traced("sample_remove") {
        lock.lock()
        defer { lock.unlock() }
        return try transactional {
          let owner = try query(
            "SELECT person_id,consent_id FROM voice_samples WHERE id=?", [.text(sample.uuidString)]
          ) { (self.text($0, 0), self.text($0, 1)) }.first
          guard let owner, let person = UUID(uuidString: owner.0) else { return false }
          try run("DELETE FROM voice_samples WHERE id=?", [.text(sample.uuidString)])
          try run("DELETE FROM consents WHERE id=?", [.text(owner.1)])
          try touchSampleSet(person, now: now, bumpGeneration: true)
          return true
        }
      }
    }

    public func removePerson(_ id: UUID) throws {
      try traced("person_remove") {
        lock.lock()
        defer { lock.unlock() }
        try transactional {
          try run("DELETE FROM people WHERE id=?", [.text(id.uuidString)])
        }
        try checkpoint()
      }
    }

    public func checkpoint() throws {
      lock.lock()
      defer { lock.unlock() }
      let busy = try query("PRAGMA wal_checkpoint(TRUNCATE)") { sqlite3_column_int($0, 0) }
      if busy.first ?? 0 != 0 { throw PeopleStoreError.busy }
    }
  }

  public protocol VoiceSampleSealer: Sendable {
    func seal(_ plaintext: Data, key: Data, aad: Data) throws -> (nonce: Data, ciphertext: Data)
    func open(nonce: Data, ciphertext: Data, key: Data, aad: Data) throws -> Data
  }

  enum VoiceSampleCoding {
    static func aad(person: UUID, sample: UUID, model: String, dim: Int, keyID: String) -> Data {
      Data("\(person.uuidString)|\(sample.uuidString)|\(model)|\(dim)|\(keyID)".utf8)
    }

    static func bytes(_ vector: [Float]) -> Data {
      var plain = Data(capacity: vector.count * 4)
      for value in vector {
        withUnsafeBytes(of: value.bitPattern.littleEndian) { plain.append(contentsOf: $0) }
      }
      return plain
    }

    static func vector(_ plain: Data) -> [Float]? {
      guard plain.count % 4 == 0 else { return nil }
      let bytes = [UInt8](plain)
      return stride(from: 0, to: bytes.count, by: 4).map { offset in
        let bits =
          UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
          | UInt32(bytes[offset + 3]) << 24
        return Float(bitPattern: bits)
      }
    }
  }
#endif
