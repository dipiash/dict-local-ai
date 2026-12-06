import Foundation

#if os(macOS)
  import XCTest

  @testable import DictStorage

  final class VoiceDataLockTests: XCTestCase {
    private final class Results: @unchecked Sendable {
      private let lock = NSLock()
      private var values: [String] = []
      func add(_ value: String) { lock.withLock { values.append(value) } }
      var all: [String] { lock.withLock { values } }
    }

    private func watchLock(_ f: PeopleFixture, probe: UUID) -> Results {
      let results = Results()
      let history = f.history
      f.history.purgeStepHook = { name, index in
        guard index == 0 else { return }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
          _ = try? history.layoutHash(for: probe)
          done.signal()
        }
        results.add("\(name):\(done.wait(timeout: .now() + 3) == .success ? "free" : "held")")
      }
      return results
    }

    private func linkedRecordings(_ f: PeopleFixture, person: UUID, count: Int = 3) throws
      -> [(id: UUID, layout: String)]
    {
      try (0..<count).map { _ in
        let recording = try f.recording()
        try f.coordinator.assignManual(
          recording: recording.id, slot: "1", person: person, layoutHash: recording.layout)
        try f.coordinator.rejectCandidate(
          recording: recording.id, slot: "2", person: person, layoutHash: recording.layout)
        return recording
      }
    }

    func testDeletingAPersonLeavesTheHistoryLockFreeBetweenRecordings() throws {
      let f = try PeopleFixture()
      let anna = try f.people().createPerson(name: "Anna")
      let recordings = try linkedRecordings(f, person: anna.id)
      let results = watchLock(f, probe: recordings[2].id)
      try f.coordinator.deletePerson(anna.id, removeNames: false)
      XCTAssertEqual(results.all.sorted(), ["auto:free", "unlink:free"])
      XCTAssertEqual(try f.history.assignmentRows(person: anna.id), 0)
    }

    func testMergingLeavesTheHistoryLockFreeBetweenRecordings() throws {
      let f = try PeopleFixture()
      let people = try f.people()
      let source = try people.createPerson(name: "Dup")
      let target = try people.createPerson(name: "Real")
      let recordings = try linkedRecordings(f, person: source.id)
      let results = watchLock(f, probe: recordings[2].id)
      try f.coordinator.mergePeople(source: source.id, into: target.id)
      XCTAssertEqual(results.all, ["merge:free"])
      XCTAssertEqual(try f.history.assignmentRows(person: source.id), 0)
      XCTAssertEqual(try f.history.assignmentRows(person: target.id), 6)
    }

    func testTheHookSeesAHeldLockWhenTheCleanupKeepsIt() throws {
      let f = try PeopleFixture()
      let recording = try f.recording()
      let results = watchLock(f, probe: recording.id)
      try f.history.withHistoryLock { try f.history.purgeStepHook?("control", 0) }
      XCTAssertEqual(results.all, ["control:held"])
    }

    func testExistingPeopleDoesNotCreateTheFolderAndFindsItAfterTheFirstWrite() throws {
      let f = try PeopleFixture()
      XCTAssertNil(try f.coordinator.existingPeople())
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: PeopleDirectory.lockURL(for: f.peopleDirectory).path)
      )
      _ = try f.people().createPerson(name: "Anna")
      XCTAssertEqual(try f.coordinator.existingPeople()?.people().count, 1)
    }

    func testTheFolderRemovedByAPurgeIsNotBroughtBackByAReader() throws {
      let f = try PeopleFixture()
      _ = try f.people().createPerson(name: "Anna")
      try f.coordinator.deleteAllVoiceData(removeNames: false)
      XCTAssertNil(try f.coordinator.existingPeople())
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testTheOpenCheckRunsUnderTheLockSoAMissingFolderIsNotCreated() throws {
      let f = try PeopleFixture()
      XCTAssertThrowsError(
        try PeopleStore(
          directory: f.peopleDirectory, keyProvider: f.keys, sealer: TestSealer(),
          createIfMissing: false)
      ) { XCTAssertEqual($0 as? PeopleStoreError, .notFound) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testAFolderThatVanishesWhileTheColdOpenWaitsForTheLockIsNotCreated() throws {
      let f = try PeopleFixture()
      _ = try f.people().createPerson(name: "Anna")
      f.coordinator.closePeople()
      let cold = VoiceDataCoordinator(
        directory: f.peopleDirectory, history: f.history, keyProvider: f.keys, sealer: TestSealer())
      let lockPath = PeopleDirectory.lockURL(for: f.peopleDirectory).path
      let lockFile = open(lockPath, O_CREAT | O_RDWR, 0o600)
      XCTAssertGreaterThanOrEqual(lockFile, 0)
      defer { close(lockFile) }
      XCTAssertEqual(flock(lockFile, LOCK_EX | LOCK_NB), 0)
      let opened = DispatchSemaphore(value: 0)
      let outcome = Results()
      Thread.detachNewThread {
        let store = try? cold.existingPeople()
        outcome.add(store == nil ? "nil" : "store")
        opened.signal()
      }
      let early = opened.wait(timeout: .now() + 0.3)
      XCTAssertEqual(early, .timedOut, "The open must wait for the lock")
      try FileManager.default.removeItem(at: f.peopleDirectory)
      flock(lockFile, LOCK_UN)
      XCTAssertEqual(opened.wait(timeout: .now() + 5), .success)
      XCTAssertEqual(outcome.all, ["nil"])
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testDeleteIsRefusedWhenTheLinkedCountChangedAndNothingChanges() throws {
      let f = try PeopleFixture()
      let anna = try f.people().createPerson(name: "Anna")
      let first = try f.recording()
      try f.coordinator.assignManual(
        recording: first.id, slot: "1", person: anna.id, layoutHash: first.layout)
      let second = try f.recording()
      try f.coordinator.assignManual(
        recording: second.id, slot: "1", person: anna.id, layoutHash: second.layout)
      XCTAssertThrowsError(
        try f.coordinator.deletePerson(anna.id, removeNames: false, expectedRecordings: 1)
      ) { XCTAssertEqual($0 as? VoiceDataError, .impactChanged(2)) }
      XCTAssertNotNil(try f.coordinator.people().person(id: anna.id))
      XCTAssertEqual(try f.history.unfinishedPurges().count, 0, "No journal row is left behind")
      XCTAssertEqual(try f.history.assignmentRows(person: anna.id), 2)
      try f.coordinator.deletePerson(anna.id, removeNames: false, expectedRecordings: 2)
      XCTAssertNil(try f.coordinator.people().person(id: anna.id))
    }

    func testMergeIsRefusedWhenTheConflictCountChanged() throws {
      let f = try PeopleFixture()
      let people = try f.people()
      let source = try people.createPerson(name: "Dup")
      let target = try people.createPerson(name: "Real")
      for _ in 0..<2 {
        let recording = try f.recording()
        try f.coordinator.assignManual(
          recording: recording.id, slot: "1", person: source.id, layoutHash: recording.layout)
        try f.coordinator.rejectCandidate(
          recording: recording.id, slot: "1", person: target.id, layoutHash: recording.layout)
      }
      XCTAssertEqual(try f.history.mergeContradictions(source: source.id, target: target.id), 2)
      XCTAssertThrowsError(
        try f.coordinator.mergePeople(source: source.id, into: target.id, expectedConflicts: 1)
      ) { XCTAssertEqual($0 as? VoiceDataError, .impactChanged(2)) }
      XCTAssertNotNil(try people.person(id: source.id))
      XCTAssertEqual(try f.history.unfinishedPurges().count, 0)
      let merged = try f.coordinator.mergePeople(
        source: source.id, into: target.id, expectedConflicts: 2)
      XCTAssertEqual(merged, 2)
    }

    private func person(_ f: PeopleFixture, linkedTo count: Int) throws -> (
      person: PersonRecord, recordings: [UUID]
    ) {
      let person = try f.people().createPerson(name: "Anna")
      var ids: [UUID] = []
      for _ in 0..<count {
        let recording = try f.recording()
        try f.coordinator.assignManual(
          recording: recording.id, slot: "1", person: person.id, layoutHash: recording.layout)
        ids.append(recording.id)
      }
      return (person, ids)
    }

    func testALinkAddedBetweenTheCountAndTheJournalRowStopsTheDelete() throws {
      let f = try PeopleFixture()
      let anna = try person(f, linkedTo: 1).person
      let extra = try f.recording()
      f.coordinator.beforeBegin = { [coordinator = f.coordinator] in
        try? coordinator.assignManual(
          recording: extra.id, slot: "1", person: anna.id, layoutHash: extra.layout)
      }
      XCTAssertThrowsError(
        try f.coordinator.deletePerson(anna.id, removeNames: false, expectedRecordings: 1)
      ) { XCTAssertEqual($0 as? VoiceDataError, .impactChanged(2)) }
      f.coordinator.beforeBegin = nil
      XCTAssertNotNil(try f.coordinator.people().person(id: anna.id), "Nothing was deleted")
      XCTAssertEqual(try f.history.unfinishedPurges().count, 0, "No journal row")
      XCTAssertEqual(try f.history.assignmentRows(person: anna.id), 2, "No link was removed")
    }

    func testAConflictAddedBetweenTheCountAndTheJournalRowStopsTheMerge() throws {
      let f = try PeopleFixture()
      let people = try f.people()
      let source = try people.createPerson(name: "Dup")
      let target = try people.createPerson(name: "Real")
      let extra = try f.recording()
      f.coordinator.beforeBegin = { [coordinator = f.coordinator] in
        try? coordinator.assignManual(
          recording: extra.id, slot: "1", person: source.id, layoutHash: extra.layout)
        try? coordinator.rejectCandidate(
          recording: extra.id, slot: "1", person: target.id, layoutHash: extra.layout)
      }
      XCTAssertThrowsError(
        try f.coordinator.mergePeople(source: source.id, into: target.id, expectedConflicts: 0)
      ) { XCTAssertEqual($0 as? VoiceDataError, .impactChanged(1)) }
      f.coordinator.beforeBegin = nil
      XCTAssertNotNil(try people.person(id: source.id), "Nothing was merged")
      XCTAssertEqual(try f.history.unfinishedPurges().count, 0)
      XCTAssertEqual(try f.history.assignments(for: extra.id).count, 2)
    }

    func testARecordDeletedInParallelOnlyLowersTheNumberAndTheDeleteGoesOn() throws {
      let f = try PeopleFixture()
      let linked = try person(f, linkedTo: 2)
      let victim = linked.recordings[0]
      f.coordinator.beforeBegin = { [history = f.history] in try? history.delete(victim) }
      XCTAssertNoThrow(
        try f.coordinator.deletePerson(linked.person.id, removeNames: false, expectedRecordings: 2))
      XCTAssertNil(try f.coordinator.people().person(id: linked.person.id))
    }

    func testFinishingADeleteAllThatNeverReachedItsFirstStepCreatesNoFolder() throws {
      let f = try PeopleFixture()
      f.coordinator.faultInjection = { scope, step, phase in
        if scope == .all, step == 2, phase == .before { throw CocoaError(.userCancelled) }
      }
      XCTAssertThrowsError(try f.coordinator.deleteAllVoiceData(removeNames: false))
      f.coordinator.faultInjection = nil
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
      XCTAssertEqual(try f.history.unfinishedPurges().count, 1)
      f.coordinator.faultInjection = { scope, step, phase in
        if scope == .all, step == 2, phase == .after { throw CocoaError(.userCancelled) }
      }
      XCTAssertThrowsError(try f.coordinator.resumePendingPurges())
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: f.peopleDirectory.path), "Recovery made the folder")
      f.coordinator.faultInjection = nil
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertEqual(try f.history.unfinishedPurges().count, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testNamesSurviveADeleteAllThatDiedBeforeItsFirstStep() throws {
      let f = try PeopleFixture()
      let made = try person(f, linkedTo: 1)
      let anna = made.person
      let linked = made.recordings[0]
      f.coordinator.faultInjection = { scope, step, phase in
        if scope == .all, step == 2, phase == .before { throw CocoaError(.userCancelled) }
      }
      XCTAssertThrowsError(try f.coordinator.deleteAllVoiceData(removeNames: false))
      f.coordinator.faultInjection = nil
      XCTAssertNotNil(try f.coordinator.existingPeople()?.person(id: anna.id), "Folder is intact")
      try f.restart()
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertEqual(try f.history.load(linked)?.speakerNames["1"], "Anna")
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testReconcilingWithoutAFolderCreatesNoneAndDropsTheOrphans() throws {
      let f = try PeopleFixture()
      let anna = try person(f, linkedTo: 1).person
      f.coordinator.closePeople()
      try FileManager.default.removeItem(at: f.peopleDirectory)
      let outcome = try f.coordinator.reconcileOrphanedAssignments()
      XCTAssertEqual(outcome.linksRemoved, 1)
      XCTAssertEqual(try f.history.assignmentRows(person: anna.id), 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testAReaderOpeningTheStoreDoesNotHoldTheCoordinatorWhileItWaitsForThePurgeLock() throws {
      let f = try PeopleFixture(busyTimeoutMillis: 4_000)
      _ = try f.people().createPerson(name: "Anna")
      f.coordinator.closePeople()
      let held = try XCTUnwrap(PurgeLock.acquire(for: f.peopleDirectory))
      let opened = DispatchSemaphore(value: 0)
      let coordinator = f.coordinator
      Thread.detachNewThread {
        _ = try? coordinator.existingPeople()
        opened.signal()
      }
      Thread.sleep(forTimeInterval: 0.3)
      let start = ProcessInfo.processInfo.systemUptime
      f.coordinator.closePeople()
      let took = ProcessInfo.processInfo.systemUptime - start
      held.release()
      XCTAssertLessThan(took, 1.0, "closePeople waited for the opener, which waited for the purge")
      XCTAssertEqual(opened.wait(timeout: .now() + 6), .success)
    }
  }
#endif
