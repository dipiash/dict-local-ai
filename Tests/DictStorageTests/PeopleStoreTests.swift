import Foundation

#if os(macOS)
  import CSQLite
  import XCTest

  @testable import DictStorage

  final class PeopleStoreTests: XCTestCase {
    private func mode(_ url: URL) throws -> Int {
      try XCTUnwrap(
        FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func rawDatabase(_ fixture: PeopleFixture, _ body: (OpaquePointer) throws -> Void)
      throws
    {
      var pointer: OpaquePointer?
      let path = fixture.peopleDirectory.appendingPathComponent("people.sqlite3").path
      XCTAssertEqual(sqlite3_open_v2(path, &pointer, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
      defer { sqlite3_close(pointer) }
      try body(try XCTUnwrap(pointer))
    }

    private func exec(_ db: OpaquePointer, _ sql: String) -> Int32 {
      sqlite3_exec(db, sql, nil, nil, nil)
    }

    func testNewDatabaseHasSchemaVersionOne() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      XCTAssertEqual(try store.userVersion(), 1)
      XCTAssertEqual(PeopleStore.schemaVersion, 1)
    }

    func testNewerSchemaIsRefusedAndNothingIsChanged() throws {
      let fixture = try PeopleFixture()
      _ = try fixture.people()
      fixture.coordinator.closePeople()
      try rawDatabase(fixture) { XCTAssertEqual(exec($0, "PRAGMA user_version=2"), SQLITE_OK) }
      XCTAssertThrowsError(try fixture.coordinator.people()) {
        XCTAssertEqual($0 as? PeopleStoreError, .unsupportedVersion(2))
      }
    }

    func testFolderAndEveryFileAreOwnerOnlyInWriteAheadMode() throws {
      let fixture = try PeopleFixture(journalMode: .wal)
      let store = try fixture.people()
      let person = try store.createPerson(name: "Perm")
      _ = try fixture.addSample(person.id)
      let names = try FileManager.default.contentsOfDirectory(atPath: fixture.peopleDirectory.path)
      XCTAssertTrue(names.contains("people.sqlite3-wal"), "The log file is missing: \(names)")
      XCTAssertTrue(names.contains("people.sqlite3-shm"))
      XCTAssertEqual(try mode(fixture.peopleDirectory), 0o700)
      for name in names {
        XCTAssertEqual(try mode(fixture.peopleDirectory.appendingPathComponent(name)), 0o600, name)
      }
    }

    func testFilesAreOwnerOnlyEvenWithAnOpenUmask() throws {
      let old = umask(0)
      defer { umask(old) }
      let fixture = try PeopleFixture(journalMode: .wal)
      let person = try fixture.people().createPerson(name: "Umask")
      _ = try fixture.addSample(person.id)
      for name in try FileManager.default.contentsOfDirectory(atPath: fixture.peopleDirectory.path)
      {
        XCTAssertEqual(try mode(fixture.peopleDirectory.appendingPathComponent(name)), 0o600, name)
      }
    }

    func testAFileThatCannotBeMadePrivateFailsTheOpenInsteadOfStayingReadable() throws {
      let fixture = try PeopleFixture(journalMode: .wal)
      _ = try fixture.people()
      fixture.coordinator.closePeople()
      let stuck = fixture.peopleDirectory.appendingPathComponent("stuck.bin")
      try Data([1]).write(to: stuck)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o644, .immutable: true], ofItemAtPath: stuck.path)
      defer {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
      }
      XCTAssertThrowsError(try fixture.coordinator.people(), "chmod failed and nobody was told")
    }

    private static func stuckFile(in directory: URL, name: String = "stuck.bin") -> URL {
      let stuck = directory.appendingPathComponent(name)
      try? Data([1]).write(to: stuck)
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o644, .immutable: true], ofItemAtPath: stuck.path)
      return stuck
    }

    private func release(_ directory: URL) {
      for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
        try? FileManager.default.setAttributes(
          [.immutable: false], ofItemAtPath: directory.appendingPathComponent(name).path)
      }
    }

    func testRestoredFilesAreMadePrivateBeforeSQLiteOpensThem() throws {
      let fixture = try PeopleFixture(journalMode: .wal)
      _ = try fixture.people()
      fixture.coordinator.closePeople()
      let database = fixture.peopleDirectory.appendingPathComponent("people.sqlite3")
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path)
      for name in ["-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: database.path + name)
      }
      _ = Self.stuckFile(in: fixture.peopleDirectory)
      defer { release(fixture.peopleDirectory) }
      XCTAssertThrowsError(try fixture.coordinator.people())
      XCTAssertEqual(try mode(database), 0o600)
      XCTAssertFalse(FileManager.default.fileExists(atPath: database.path + "-wal"))
      XCTAssertFalse(FileManager.default.fileExists(atPath: database.path + "-shm"))
    }

    func testAFileThatCannotBeMadePrivateFailsTheWriteBeforeItIsSaved() throws {
      let fixture = try PeopleFixture(journalMode: .wal)
      let store = try fixture.people()
      let directory = fixture.peopleDirectory
      defer { release(directory) }
      store.beforeCommit = { _ = PeopleStoreTests.stuckFile(in: directory) }
      XCTAssertThrowsError(try store.createPerson(name: "Never saved"))
      store.beforeCommit = nil
      XCTAssertTrue(try store.people().isEmpty, "A failed write must leave nothing behind")
    }

    func testAPermissionProblemAfterTheCommitIsAnEventNotAFailureOfTheSavedWrite() throws {
      let fixture = try PeopleFixture(journalMode: .wal)
      let store = try fixture.people()
      let directory = fixture.peopleDirectory
      defer { release(directory) }
      store.afterCommit = { _ = PeopleStoreTests.stuckFile(in: directory) }
      let person = try store.createPerson(name: "Saved")
      XCTAssertEqual(try store.people().map(\.id), [person.id], "A retry would make a duplicate")
      XCTAssertTrue(hasEvent(fixture.events, "people_permission_failed"))
    }

    func testRollbackJournalFileIsOwnerOnlyToo() throws {
      let fixture = try PeopleFixture(journalMode: .delete)
      let store = try fixture.people()
      let person = try store.createPerson(name: "Journal")
      let seen = PermissionBox()
      store.beforeCommit = { [directory = fixture.peopleDirectory] in
        let journal = directory.appendingPathComponent("people.sqlite3-journal")
        let attributes = try? FileManager.default.attributesOfItem(atPath: journal.path)
        seen.set(attributes?[.posixPermissions] as? Int)
      }
      _ = try fixture.addSample(person.id)
      XCTAssertEqual(seen.value, 0o600, "The -journal file did not exist or was not 0600")
      let names = try FileManager.default.contentsOfDirectory(atPath: fixture.peopleDirectory.path)
      XCTAssertFalse(names.contains { $0.hasSuffix("-wal") }, "Delete mode must not use a log")
    }

    func testFolderPathFollowsTheDataFolder() {
      let data = URL(fileURLWithPath: "/tmp/dict-iso-data", isDirectory: true)
      XCTAssertEqual(PeopleDirectory.url(dataDirectory: data).path, "/tmp/dict-iso-data/People")
    }

    func testIsolatedFolderGetsItsOwnKeyName() {
      let production = URL(fileURLWithPath: "/Users/x/Library/Application Support/Dict Local AI")
      let isolated = URL(fileURLWithPath: "/tmp/dict-test-data-1")
      let other = URL(fileURLWithPath: "/tmp/dict-test-data-2")
      let normal = VoiceKeyScope.service(dataDirectory: production, productionDirectory: production)
      XCTAssertEqual(normal, VoiceKeyScope.productionService)
      let first = VoiceKeyScope.service(dataDirectory: isolated, productionDirectory: production)
      let second = VoiceKeyScope.service(dataDirectory: other, productionDirectory: production)
      XCTAssertNotEqual(first, normal)
      XCTAssertNotEqual(first, second)
      XCTAssertEqual(
        first, VoiceKeyScope.service(dataDirectory: isolated, productionDirectory: production))
    }

    func testDamagedAndPartialFilesAreReportedNotUsed() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      for index in 0..<20 { try store.createPerson(name: "Person \(index)") }
      store.close()
      fixture.coordinator.closePeople()
      let file = fixture.peopleDirectory.appendingPathComponent("people.sqlite3")
      let whole = try Data(contentsOf: file)

      try Data(whole.prefix(whole.count / 2)).write(to: file)
      for suffix in ["-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: file.path + suffix)
      }
      XCTAssertThrowsError(try fixture.coordinator.people()) {
        XCTAssertEqual($0 as? PeopleStoreError, .corrupt)
      }

      try Data("not a database at all, only some text".utf8).write(to: file)
      XCTAssertThrowsError(try fixture.coordinator.people()) {
        XCTAssertEqual($0 as? PeopleStoreError, .corrupt)
      }

      try whole.write(to: file)
      XCTAssertEqual(try fixture.coordinator.people().people().count, 20)
    }

    func testCopiedFolderWithoutKeyReadsAsKeyAbsent() throws {
      let fixture = try PeopleFixture()
      let person = try fixture.people().createPerson(name: "Restore")
      let sample = try fixture.addSample(person.id)
      let restoredKeys = InMemoryVoiceKeyProvider()
      let restored = try PeopleStore(
        directory: fixture.peopleDirectory, keyProvider: restoredKeys, sealer: TestSealer())
      XCTAssertThrowsError(try restored.vector(of: sample.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .keyAbsent)
      }
      XCTAssertThrowsError(
        try restored.addSample(
          person: person.id, modelID: PeopleFixture.model.modelID, vector: [1, 2, 3, 4],
          netSpeechSeconds: 9, source: .microphone, consent: PeopleFixture.consent)
      ) { XCTAssertEqual($0 as? PeopleStoreError, .keyAbsent) }
      XCTAssertEqual(restoredKeys.createCount, 0, "A key must not be created over old samples")
    }

    private final class RacingKeyProvider: VoiceKeyProvider, @unchecked Sendable {
      let inner: InMemoryVoiceKeyProvider
      private var raced = false
      init(_ inner: InMemoryVoiceKeyProvider) { self.inner = inner }
      func lookup(keyID: String) -> VoiceKeyLookup {
        if !raced {
          raced = true
          _ = try? inner.create(keyID: keyID)
          return .absent
        }
        return inner.lookup(keyID: keyID)
      }
      func create(keyID: String) throws -> Data { try inner.create(keyID: keyID) }
      func delete(keyID: String) throws { try inner.delete(keyID: keyID) }
    }

    func testFirstSampleUsesTheKeyThatAnotherProcessCreatedFirst() throws {
      let fixture = try PeopleFixture()
      let racing = try PeopleStore(
        directory: fixture.peopleDirectory, keyProvider: RacingKeyProvider(fixture.keys),
        sealer: TestSealer())
      try racing.registerModel(PeopleFixture.model)
      let person = try racing.createPerson(name: "Race")
      let sample = try racing.addSample(
        person: person.id, modelID: PeopleFixture.model.modelID, vector: [0.1, 0.2, 0.3, 0.4],
        netSpeechSeconds: 9, source: .microphone, consent: PeopleFixture.consent)
      let other = try PeopleStore(
        directory: fixture.peopleDirectory, keyProvider: fixture.keys, sealer: TestSealer())
      XCTAssertEqual(try other.vector(of: sample.id), [0.1, 0.2, 0.3, 0.4])
      XCTAssertEqual(fixture.keys.createCount, 1)
    }

    func testVectorRoundTripsAndOnlyCiphertextIsStored() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Round")
      let vector: [Float] = [0.125, -0.5, 3.75, 1e-3]
      let sample = try fixture.addSample(person.id, vector: vector)
      XCTAssertEqual(try store.vector(of: sample.id), vector)
      try rawDatabase(fixture) { db in
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT ciphertext,nonce FROM voice_samples", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_bytes(stmt, 0), 4 * 4 + 16)
        XCTAssertNotEqual(
          Data(bytes: sqlite3_column_blob(stmt, 0), count: 16),
          VoiceSampleCoding.bytes(vector), "The vector must not be stored as it is")
        XCTAssertEqual(sqlite3_column_bytes(stmt, 1), 12)
      }
    }

    func testVectorOfAnotherDimensionIsRejectedByApiAndByDatabase() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Dim")
      XCTAssertThrowsError(try fixture.addSample(person.id, vector: [1, 2, 3])) {
        XCTAssertEqual($0 as? PeopleStoreError, .dimensionMismatch)
      }
      XCTAssertEqual(try store.samples(of: person.id).count, 0)
      let good = try fixture.addSample(person.id)
      try rawDatabase(fixture) { db in
        sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil)
        let sql = """
          INSERT INTO voice_samples SELECT 'forged',person_id,model_id,7,nonce,ciphertext,key_id,
          net_speech_seconds,quality_flags,source_kind,consent_id,created_at FROM voice_samples
          """
        XCTAssertNotEqual(exec(db, sql), SQLITE_OK, "The row with dim=7 must be refused")
      }
      XCTAssertEqual(try store.samples(of: person.id).map(\.id), [good.id])
    }

    func testMovedRowFailsAuthentication() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let alice = try store.createPerson(name: "Alice")
      let bob = try store.createPerson(name: "Bob")
      var other = PeopleFixture.model
      other.modelID = "test-model-b"
      other.dimension = 4
      try store.registerModel(other)
      let one = try fixture.addSample(alice.id)
      let two = try fixture.addSample(alice.id, vector: [9, 8, 7, 6])
      XCTAssertEqual(try store.vector(of: one.id), [0.1, 0.2, 0.3, 0.4])

      func expectBroken(_ sql: String, _ label: String) throws {
        try rawDatabase(fixture) {
          XCTAssertEqual(exec($0, "PRAGMA foreign_keys=ON"), SQLITE_OK)
          XCTAssertEqual(exec($0, sql), SQLITE_OK, label)
        }
        XCTAssertThrowsError(try store.vector(of: one.id), label) {
          XCTAssertEqual($0 as? PeopleStoreError, .decryptionFailed, label)
        }
      }
      let restore = { (column: String, value: String) throws in
        try self.rawDatabase(fixture) {
          _ = self.exec(
            $0, "UPDATE voice_samples SET \(column)=\(value) WHERE id='\(one.id.uuidString)'")
        }
      }
      try expectBroken(
        "UPDATE voice_samples SET person_id='\(bob.id.uuidString)' WHERE id='\(one.id.uuidString)'",
        "person")
      try restore("person_id", "'\(alice.id.uuidString)'")
      XCTAssertEqual(try store.vector(of: one.id), [0.1, 0.2, 0.3, 0.4])

      try expectBroken(
        "UPDATE voice_samples SET model_id='test-model-b' WHERE id='\(one.id.uuidString)'", "model")
      try restore("model_id", "'test-model-a'")

      fixture.keys.alias("voice-key-2", of: PeopleStore.currentKeyID)
      try expectBroken(
        "UPDATE voice_samples SET key_id='voice-key-2' WHERE id='\(one.id.uuidString)'", "key id")
      try restore("key_id", "'voice-key-1'")

      try expectBroken(
        """
        UPDATE voice_samples SET ciphertext=(SELECT ciphertext FROM voice_samples WHERE id='\(two.id.uuidString)'),
        nonce=(SELECT nonce FROM voice_samples WHERE id='\(two.id.uuidString)') WHERE id='\(one.id.uuidString)'
        """, "sample")
    }

    func testChangedDimColumnBreaksTheTag() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Dim2")
      let sample = try fixture.addSample(person.id)
      try rawDatabase(fixture) {
        XCTAssertEqual(
          exec($0, "UPDATE voice_samples SET dim=8 WHERE id='\(sample.id.uuidString)'"), SQLITE_OK)
      }
      XCTAssertThrowsError(try store.vector(of: sample.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .decryptionFailed)
      }
    }

    func testThreeKeyStatesAreTold() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Keys")
      let sample = try fixture.addSample(person.id)
      XCTAssertEqual(fixture.keys.createCount, 1)

      fixture.keys.force(.denied)
      XCTAssertThrowsError(try store.vector(of: sample.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .keyDenied)
      }
      XCTAssertThrowsError(try fixture.addSample(person.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .keyDenied)
      }
      fixture.keys.force(.unavailable)
      XCTAssertThrowsError(try store.vector(of: sample.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .keyUnavailable)
      }
      XCTAssertTrue(PeopleStoreError.keyUnavailable.isRetryable)
      XCTAssertFalse(PeopleStoreError.keyDenied.isRetryable)
      fixture.keys.force(.absent)
      XCTAssertThrowsError(try store.vector(of: sample.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .keyAbsent)
      }
      XCTAssertThrowsError(try fixture.addSample(person.id)) {
        XCTAssertEqual($0 as? PeopleStoreError, .keyAbsent)
      }
      XCTAssertEqual(fixture.keys.createCount, 1, "No new key while samples exist")
      fixture.keys.force(nil)
      XCTAssertEqual(try store.vector(of: sample.id), [0.1, 0.2, 0.3, 0.4])
      XCTAssertEqual(try store.samples(of: person.id).count, 1, "Nothing was deleted")
    }

    func testFirstSampleCreatesTheKeyOnlyOnce() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "First")
      XCTAssertFalse(fixture.keys.hasKey(PeopleStore.currentKeyID))
      _ = try fixture.addSample(person.id)
      _ = try fixture.addSample(person.id)
      XCTAssertEqual(fixture.keys.createCount, 1)
    }

    func testSampleNeedsConsentAndAnActiveRegisteredModel() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Consent")
      let empty = ConsentStatement(
        statementVersion: "", locale: "en", subject: .selfPerson, scope: "x")
      XCTAssertThrowsError(
        try store.addSample(
          person: person.id, modelID: PeopleFixture.model.modelID, vector: [1, 2, 3, 4],
          netSpeechSeconds: 9, source: .microphone, consent: empty))
      XCTAssertThrowsError(
        try store.addSample(
          person: person.id, modelID: "unknown", vector: [1, 2, 3, 4], netSpeechSeconds: 9,
          source: .microphone, consent: PeopleFixture.consent))
      try store.setModelStatus(PeopleFixture.model.modelID, .retired)
      XCTAssertThrowsError(try fixture.addSample(person.id))
      XCTAssertEqual(try store.samples(of: person.id).count, 0)
      XCTAssertFalse(fixture.keys.hasKey(PeopleStore.currentKeyID), "A refused sample made a key")
    }

    func testEverySampleHasItsOwnConsentThatGoesWithIt() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Consents")
      let one = try fixture.addSample(person.id)
      let two = try fixture.addSample(person.id)
      XCTAssertNotEqual(one.consentID, two.consentID)
      XCTAssertEqual(try store.consent(for: one.id)?.statement, PeopleFixture.consent)
      try store.removeSample(one.id)
      XCTAssertNil(try store.consent(for: one.id))
      try rawDatabase(fixture) { db in
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT count(*) FROM consents", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 1)
      }
    }

    func testModelIdentityCannotBeReplaced() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      XCTAssertNoThrow(try store.registerModel(PeopleFixture.model))
      var changed = PeopleFixture.model
      changed.weightsSHA256 = String(repeating: "b", count: 64)
      XCTAssertThrowsError(try store.registerModel(changed))
      var bad = PeopleFixture.model
      bad.modelID = "a|b"
      XCTAssertThrowsError(try store.registerModel(bad))
    }

    func testSampleSetVersionAndGenerationAndSelfVerification() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let me = try store.createPerson(name: "Me", isSelf: true)
      XCTAssertThrowsError(try store.createPerson(name: "Me again", isSelf: true))
      let one = try fixture.addSample(me.id)
      XCTAssertEqual(try store.person(id: me.id)?.sampleSetVersion, 1)
      XCTAssertEqual(try store.person(id: me.id)?.generation, 0)
      try store.markSelfVerified(me.id, modelID: PeopleFixture.model.modelID)
      let verified = try XCTUnwrap(try store.person(id: me.id))
      XCTAssertEqual(verified.selfVerifiedSetVersion, 1)
      XCTAssertNotNil(verified.selfVerifiedAt)

      _ = try fixture.addSample(me.id)
      var current = try XCTUnwrap(try store.person(id: me.id))
      XCTAssertNil(current.selfVerifiedAt, "Adding a sample must reset the verification")
      XCTAssertEqual(current.sampleSetVersion, 2)

      try store.markSelfVerified(me.id, modelID: PeopleFixture.model.modelID)
      try store.removeSample(one.id)
      current = try XCTUnwrap(try store.person(id: me.id))
      XCTAssertNil(current.selfVerifiedModelID, "Removing a sample must reset the verification")
      XCTAssertEqual(current.sampleSetVersion, 3)
      XCTAssertEqual(current.generation, 1)
      XCTAssertFalse(try store.removeSample(one.id), "A repeated removal changes nothing")
      XCTAssertEqual(try store.person(id: me.id)?.generation, 1)
    }

    func testBusyWriteGivesARepeatableErrorAndNothingIsLost() throws {
      let fixture = try PeopleFixture(busyTimeoutMillis: 30)
      let store = try fixture.people()
      let person = try store.createPerson(name: "Busy")
      var blocker: OpaquePointer?
      let path = fixture.peopleDirectory.appendingPathComponent("people.sqlite3").path
      XCTAssertEqual(sqlite3_open_v2(path, &blocker, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
      defer { sqlite3_close(blocker) }
      XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)

      XCTAssertThrowsError(try store.rename(person.id, to: "Renamed")) {
        XCTAssertEqual($0 as? PeopleStoreError, .busy)
        XCTAssertTrue(VoiceDataCoordinator.isRetryable($0))
      }
      XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
      XCTAssertNoThrow(try store.rename(person.id, to: "Renamed"))
      XCTAssertEqual(try store.person(id: person.id)?.displayName, "Renamed")
    }

    func testNoSecretOrVectorAppearsInStoreEvents() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "MARKER-PROFILE-NAME")
      let vector: [Float] = [0.4242, 0.5151, 0.6262, 0.7373]
      let sample = try fixture.addSample(person.id, vector: vector)
      _ = try? store.vector(of: UUID())
      fixture.keys.force(.denied)
      _ = try? store.vector(of: sample.id)
      fixture.keys.force(nil)
      let key = try XCTUnwrap(
        { () -> Data? in
          if case .found(let data) = fixture.keys.lookup(keyID: PeopleStore.currentKeyID) {
            return data
          }
          return nil
        }())
      let text = fixture.events.all.joined(separator: "\n")
      XCTAssertTrue(text.contains("people_"), "No people events were logged")
      for marker in [
        "MARKER-PROFILE-NAME", person.id.uuidString, sample.id.uuidString, "0.4242", "0.5151",
        key.map { String(format: "%02x", $0) }.joined(), key.base64EncodedString(),
        PeopleStore.currentKeyID,
      ] {
        XCTAssertFalse(text.contains(marker), "An event contains \(marker)")
      }
    }
  }

  final class PermissionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?
    func set(_ value: Int?) { lock.withLock { stored = value } }
    var value: Int? { lock.withLock { stored } }
  }
#endif
