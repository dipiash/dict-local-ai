import Foundation

#if os(macOS)
  import CSQLite
  import DictApplication
  import DictCore
  import XCTest

  @testable import DictStorage

  private struct Crash: Error {}

  private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
  }

  private let stepMatrix: [(PurgeScope, [Int])] = [
    (.person, [2, 3, 4, 5]), (.samples, [2, 3]), (.merge, [2, 3]), (.all, [2, 3, 4]),
  ]

  final class VoiceDataCoordinatorTests: XCTestCase {
    private struct Scenario: Sendable {
      let fixture: PeopleFixture
      let anna: PersonRecord
      let sample: VoiceSampleRecord
      let first: (id: UUID, layout: String)
      let second: (id: UUID, layout: String)
    }

    private func scenario(
      journal: PeopleJournalMode = .wal, names: [String: String] = [:],
      busyTimeoutMillis: Int = 5_000
    ) throws -> Scenario {
      let fixture = try PeopleFixture(journalMode: journal, busyTimeoutMillis: busyTimeoutMillis)
      let people = try fixture.people()
      let anna = try people.createPerson(name: "Anna")
      let sample = try fixture.addSample(anna.id)
      let first = try fixture.recording(names: names)
      let second = try fixture.recording()
      try fixture.coordinator.assignManual(
        recording: first.id, slot: "1", person: anna.id, layoutHash: first.layout)
      try fixture.coordinator.rejectCandidate(
        recording: first.id, slot: "2", person: anna.id, layoutHash: first.layout)
      let run = try fixture.history.beginMatchingRun(
        recording: second.id, slot: "1", modelID: PeopleFixture.model.modelID)
      try fixture.coordinator.commitAutoResult(
        run, person: anna.id, expectedGeneration: anna.generation,
        modelID: PeopleFixture.model.modelID, mode: .suggested)
      return Scenario(fixture: fixture, anna: anna, sample: sample, first: first, second: second)
    }

    private func crash(_ fixture: PeopleFixture, scope: PurgeScope, step: Int, phase: PurgePhase) {
      fixture.coordinator.faultInjection = { scopeNow, stepNow, phaseNow in
        if scopeNow == scope && stepNow == step && phaseNow == phase { throw Crash() }
      }
    }

    private func assertNoAnomaly(_ fixture: PeopleFixture, _ label: String) {
      XCTAssertFalse(
        fixture.events.all.contains { $0.hasPrefix("people_purge_anomaly") }, "anomaly: \(label)")
    }

    func testTheLockFileLivesOutsideThePeopleFolderAndKeepsItsIdentityThroughDeleteAll() throws {
      let s = try scenario()
      let f = s.fixture
      let lockURL = PeopleDirectory.lockURL(for: f.peopleDirectory)
      XCTAssertEqual(lockURL.deletingLastPathComponent().path, f.root.path)
      try f.coordinator.deleteAllVoiceData(removeNames: false)
      var before = stat()
      XCTAssertEqual(stat(lockURL.path, &before), 0, "The lock file must survive the deletion")
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
      try f.restart()
      _ = try f.coordinator.people().createPerson(name: "New")
      try f.coordinator.deleteAllVoiceData(removeNames: false)
      var after = stat()
      XCTAssertEqual(stat(lockURL.path, &after), 0)
      XCTAssertEqual(before.st_ino, after.st_ino, "A new lock file would split the exclusion")
    }

    func testDeleteAllKeepsItsStepWhileTheFolderCannotBeRemoved() throws {
      let s = try scenario()
      let f = s.fixture
      f.coordinator.closePeople()
      let stuck = f.peopleDirectory.appendingPathComponent("stuck.bin")
      try Data([1]).write(to: stuck)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600, .immutable: true], ofItemAtPath: stuck.path)
      defer {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
      }
      XCTAssertThrowsError(try f.coordinator.deleteAllVoiceData(removeNames: false))
      XCTAssertEqual(try f.history.unfinishedPurges().map(\.scope), [.all], "The row stays")
      XCTAssertEqual(try f.history.unfinishedPurges().first?.step, 2, "The step does not move")
      XCTAssertTrue(f.keys.hasKey(PeopleStore.currentKeyID), "The key is deleted last")
      try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
      XCTAssertFalse(f.keys.hasKey(PeopleStore.currentKeyID))
    }

    func testGenerationRisesOncePerOperationEvenForAnAlreadyDisabledPerson() throws {
      let s = try scenario()
      let people = try s.fixture.coordinator.people()
      try people.setEnabled(s.anna.id, false)
      let disabled = try XCTUnwrap(try people.person(id: s.anna.id)).generation
      let operation = UUID()
      try people.lockForPurge(s.anna.id, operation: operation)
      let once = try XCTUnwrap(try people.person(id: s.anna.id)).generation
      XCTAssertEqual(once, disabled + 1, "The first run of a disabled profile counts")
      try people.lockForPurge(s.anna.id, operation: operation)
      XCTAssertEqual(try XCTUnwrap(try people.person(id: s.anna.id)).generation, once)
    }

    func testAReaderThatKeepsTheLogMakesTheCheckpointFailAndTheStepStays() throws {
      let s = try scenario(busyTimeoutMillis: 30)
      let f = s.fixture
      var reader: OpaquePointer?
      let path = f.peopleDirectory.appendingPathComponent("people.sqlite3").path
      XCTAssertEqual(sqlite3_open_v2(path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
      defer { sqlite3_close(reader) }
      XCTAssertEqual(sqlite3_exec(reader, "BEGIN", nil, nil, nil), SQLITE_OK)
      XCTAssertEqual(
        sqlite3_exec(reader, "SELECT count(*) FROM people", nil, nil, nil), SQLITE_OK)
      XCTAssertThrowsError(try f.coordinator.deletePerson(s.anna.id, removeNames: false)) {
        XCTAssertTrue(VoiceDataCoordinator.isRetryable($0), "\($0)")
      }
      XCTAssertEqual(try f.history.unfinishedPurges().map(\.step), [3], "Step 4 is not done")
      XCTAssertEqual(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil), SQLITE_OK)
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertNil(try f.coordinator.people().person(id: s.anna.id))
    }

    func testOpeningThePeopleFolderForWriteFailsWhileADeleteAllIsUnfinished() throws {
      let s = try scenario()
      let f = s.fixture
      try f.coordinator.deleteAllVoiceData(removeNames: false)
      _ = try f.history.beginPurge(scope: .all, person: nil, removeNames: false)
      try f.restart()
      XCTAssertThrowsError(try f.coordinator.people()) {
        XCTAssertEqual($0 as? VoiceDataError, .deleteAllPending)
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
    }

    func testAWriteWaitsForAPurgeThatHoldsTheLockAndFailsAsBusy() throws {
      let s = try scenario(busyTimeoutMillis: 50)
      let f = s.fixture
      let people = try f.coordinator.people()
      let held = try XCTUnwrap(PurgeLock.acquire(for: f.peopleDirectory))
      let result = Collector()
      let worker = Thread {
        do { _ = try people.createPerson(name: "Late") } catch { result.add("\(error)") }
      }
      worker.start()
      while !worker.isFinished { Thread.sleep(forTimeInterval: 0.01) }
      XCTAssertEqual(result.all, ["busy"])
      held.release()
      XCTAssertNoThrow(try people.createPerson(name: "After"))
    }

    func testMergeChecksTheSourceSamplesUnderThePurgeLock() throws {
      let s = try scenario()
      let f = s.fixture
      let other = try f.people().createPerson(name: "Other")
      let held = try XCTUnwrap(PurgeLock.acquire(for: f.peopleDirectory))
      defer { held.release() }
      XCTAssertThrowsError(try f.coordinator.mergePeople(source: s.anna.id, into: other.id)) {
        XCTAssertEqual(
          $0 as? VoiceDataError, .anotherProcessIsPurging,
          "The check must not run before the lock is held")
      }
    }

    func testRecoveryRemovesTheFolderAgainWhenItCameBackAfterTheRemovalStep() throws {
      let s = try scenario()
      let f = s.fixture
      crash(f, scope: .all, step: 4, phase: .before)
      XCTAssertThrowsError(try f.coordinator.deleteAllVoiceData(removeNames: false))
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
      try FileManager.default.createDirectory(
        at: f.peopleDirectory, withIntermediateDirectories: true)
      try Data([1]).write(to: f.peopleDirectory.appendingPathComponent("late.bin"))
      try f.restart()
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.peopleDirectory.path))
      XCTAssertFalse(f.keys.hasKey(PeopleStore.currentKeyID))
    }

    func testProfileWritesAndAssignmentsOnOneCoordinatorDoNotDeadlock() throws {
      let s = try scenario()
      let f = s.fixture
      let group = DispatchGroup()
      let failures = Collector()
      DispatchQueue.global().async(group: group) {
        for index in 0..<150 {
          do { try f.coordinator.people().rename(s.anna.id, to: "Anna \(index)") } catch {
            failures.add("rename \(error)")
          }
        }
      }
      DispatchQueue.global().async(group: group) {
        for _ in 0..<150 {
          do {
            try f.coordinator.assignManual(
              recording: s.second.id, slot: "2", person: s.anna.id, layoutHash: s.second.layout)
          } catch { failures.add("assign \(error)") }
        }
      }
      XCTAssertEqual(group.wait(timeout: .now() + 30), .success, "The two writers are stuck")
      XCTAssertEqual(failures.all, [])
    }

    func testChangesOfAProfileCoveredByAnUnfinishedMergeAreRefused() throws {
      let s = try scenario()
      let f = s.fixture
      let source = try f.people().createPerson(name: "Source")
      crash(f, scope: .merge, step: 2, phase: .before)
      XCTAssertThrowsError(try f.coordinator.mergePeople(source: source.id, into: s.anna.id))
      let row = try XCTUnwrap(try f.history.unfinishedPurges().first)
      XCTAssertEqual(row.scope, .merge)
      try f.restart()
      let people = try f.coordinator.people()
      for covered in [source.id, s.anna.id] {
        XCTAssertThrowsError(
          try people.addSample(
            person: covered, modelID: PeopleFixture.model.modelID, vector: [1, 2, 3, 4],
            netSpeechSeconds: 5, source: .microphone, consent: PeopleFixture.consent)
        ) { XCTAssertEqual($0 as? VoiceDataError, .personPurgePending) }
        XCTAssertThrowsError(try people.rename(covered, to: "Renamed"))
      }
      let uncovered = try people.createPerson(name: "Free")
      XCTAssertNoThrow(try people.rename(uncovered.id, to: "Still free"))
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertNil(try people.person(id: source.id))
    }

    func testAV1FileWithoutTheStepTableIsMigratedAndAnUnfinishedDeletionFinishes() throws {
      let s = try scenario()
      let f = s.fixture
      f.coordinator.closePeople()
      var raw: OpaquePointer?
      let path = f.peopleDirectory.appendingPathComponent("people.sqlite3").path
      XCTAssertEqual(sqlite3_open_v2(path, &raw, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
      XCTAssertEqual(sqlite3_exec(raw, "DROP TABLE purge_steps", nil, nil, nil), SQLITE_OK)
      sqlite3_close(raw)
      _ = try f.history.beginPurge(scope: .person, person: s.anna.id, removeNames: false)
      try f.restart()
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertNil(try f.coordinator.people().person(id: s.anna.id))
      XCTAssertTrue(try f.history.unfinishedPurges().isEmpty)
    }

    func testDeletingAPersonFinishesAfterAKillAtEveryStepAndPhase() throws {
      for journal in [PeopleJournalMode.wal, .delete] {
        for removeNames in [false, true] {
          for step in [2, 3, 4, 5] {
            for phase in [PurgePhase.before, .after] {
              let label = "\(journal) removeNames=\(removeNames) step=\(step) \(phase)"
              let s = try scenario(journal: journal)
              let f = s.fixture
              let segments = try XCTUnwrap(try f.history.load(s.first.id)).segments
              crash(f, scope: .person, step: step, phase: phase)
              XCTAssertThrowsError(
                try f.coordinator.deletePerson(s.anna.id, removeNames: removeNames), label
              ) { XCTAssertTrue($0 is Crash, label) }

              XCTAssertEqual(try f.history.unfinishedPurges().count, 1, label)
              XCTAssertThrowsError(
                try f.coordinator.assignManual(
                  recording: s.second.id, slot: "2", person: s.anna.id, layoutHash: s.second.layout),
                label
              ) { XCTAssertEqual($0 as? VoiceLinkError, .blocked, label) }

              try f.restart()
              let outcome = try f.coordinator.resumePendingPurges()
              XCTAssertEqual(outcome, ResumeOutcome(resumed: 1, deferred: false), label)

              let people = try f.coordinator.people()
              XCTAssertNil(try people.person(id: s.anna.id), label)
              XCTAssertThrowsError(try people.vector(of: s.sample.id), label)
              XCTAssertEqual(try f.history.assignmentRows(person: s.anna.id), 0, label)
              XCTAssertEqual(try f.history.unfinishedPurges().count, 0, label)
              let stored = try XCTUnwrap(try f.history.load(s.first.id))
              XCTAssertEqual(stored.speakerNames["1"], removeNames ? nil : "Anna", label)
              XCTAssertEqual(stored.segments, segments, "Segments must not change: \(label)")
              assertNoAnomaly(f, label)
            }
          }
        }
      }
    }

    func testRepeatedResumeAfterCompletionChangesNothing() throws {
      let s = try scenario()
      try s.fixture.coordinator.deletePerson(s.anna.id, removeNames: false)
      let before = try XCTUnwrap(try s.fixture.history.load(s.first.id))
      XCTAssertEqual(try s.fixture.coordinator.resumePendingPurges().resumed, 0)
      XCTAssertEqual(try s.fixture.history.load(s.first.id), before)
    }

    func testDeletingAnUnknownPersonFails() throws {
      let s = try scenario()
      XCTAssertThrowsError(try s.fixture.coordinator.deletePerson(UUID(), removeNames: false)) {
        XCTAssertEqual($0 as? PeopleStoreError, .notFound)
      }
      XCTAssertEqual(try s.fixture.history.unfinishedPurges().count, 0)
    }

    func testRevokingASampleFinishesAfterAKillAtEveryStepAndPhase() throws {
      for journal in [PeopleJournalMode.wal, .delete] {
        for step in [2, 3] {
          for phase in [PurgePhase.before, .after] {
            let label = "\(journal) step=\(step) \(phase)"
            let s = try scenario(journal: journal)
            let f = s.fixture
            let other = try f.addSample(s.anna.id, vector: [4, 3, 2, 1])
            let setBefore = try XCTUnwrap(try f.coordinator.people().person(id: s.anna.id))
            crash(f, scope: .samples, step: step, phase: phase)
            XCTAssertThrowsError(try f.coordinator.revokeSample(s.sample.id), label) {
              XCTAssertTrue($0 is Crash, label)
            }
            XCTAssertThrowsError(
              try f.coordinator.assignManual(
                recording: s.second.id, slot: "2", person: s.anna.id, layoutHash: s.second.layout),
              label
            ) { XCTAssertEqual($0 as? VoiceLinkError, .blocked, label) }

            try f.restart()
            XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1, label)
            let people = try f.coordinator.people()
            XCTAssertEqual(try people.samples(of: s.anna.id).map(\.id), [other.id], label)
            XCTAssertNil(try people.consent(for: s.sample.id), label)
            let after = try XCTUnwrap(try people.person(id: s.anna.id))
            XCTAssertEqual(after.generation, setBefore.generation + 1, "once only: \(label)")
            XCTAssertEqual(after.sampleSetVersion, setBefore.sampleSetVersion + 1, label)
            let kinds = try f.history.assignments(for: s.second.id).map(\.kind)
            XCTAssertEqual(kinds, [], "Auto rows of the person must go: \(label)")
            XCTAssertEqual(
              try f.history.assignments(for: s.first.id).map(\.kind.rawValue).sorted(),
              ["manual_assign", "manual_reject"], "Manual rows stay: \(label)")
            XCTAssertEqual(try f.history.unfinishedPurges().count, 0, label)
          }
        }
      }
    }

    func testResultOfARunThatStartedBeforeTheRevocationIsRejected() throws {
      let s = try scenario()
      let f = s.fixture
      let run = try f.history.beginMatchingRun(
        recording: s.second.id, slot: "2", modelID: PeopleFixture.model.modelID)
      let generation = try XCTUnwrap(try f.coordinator.people().person(id: s.anna.id)).generation
      try f.coordinator.revokeSample(s.sample.id)
      XCTAssertThrowsError(
        try f.coordinator.commitAutoResult(
          run, person: s.anna.id, expectedGeneration: generation,
          modelID: PeopleFixture.model.modelID, mode: .applied)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
    }

    func testResultWithAnotherModelOrAGoneOrDisabledPersonIsRejected() throws {
      let s = try scenario()
      let f = s.fixture
      let people = try f.coordinator.people()
      let run = try f.history.beginMatchingRun(
        recording: s.second.id, slot: "2", modelID: PeopleFixture.model.modelID)
      XCTAssertThrowsError(
        try f.coordinator.commitAutoResult(
          run, person: s.anna.id, expectedGeneration: s.anna.generation, modelID: "other",
          mode: .applied)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
      try people.setEnabled(s.anna.id, false)
      XCTAssertThrowsError(
        try f.coordinator.commitAutoResult(
          run, person: s.anna.id, expectedGeneration: s.anna.generation,
          modelID: PeopleFixture.model.modelID, mode: .applied)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
      try people.setEnabled(s.anna.id, true)
      XCTAssertNoThrow(
        try f.coordinator.commitAutoResult(
          run, person: s.anna.id, expectedGeneration: s.anna.generation,
          modelID: PeopleFixture.model.modelID, mode: .applied))
    }

    func testMergeRewritesLinksByTheRulesAndFinishesAfterAKill() throws {
      for step in [2, 3] {
        for phase in [PurgePhase.before, .after] {
          let label = "step=\(step) \(phase)"
          let f = try PeopleFixture()
          let people = try f.people()
          let source = try people.createPerson(name: "Dup")
          let target = try people.createPerson(name: "Real")
          let a = try f.recording()
          let b = try f.recording()
          let c = try f.recording()
          let d = try f.recording()
          let co = f.coordinator
          try co.assignManual(recording: a.id, slot: "1", person: source.id, layoutHash: a.layout)
          try co.rejectCandidate(
            recording: a.id, slot: "2", person: source.id, layoutHash: a.layout)
          try co.assignManual(recording: b.id, slot: "1", person: source.id, layoutHash: b.layout)
          try co.rejectCandidate(
            recording: b.id, slot: "1", person: target.id, layoutHash: b.layout)
          try co.rejectCandidate(
            recording: c.id, slot: "1", person: source.id, layoutHash: c.layout)
          try co.assignManual(recording: c.id, slot: "1", person: target.id, layoutHash: c.layout)
          let run = try f.history.beginMatchingRun(
            recording: d.id, slot: "1", modelID: PeopleFixture.model.modelID)
          try co.commitAutoResult(
            run, person: source.id, expectedGeneration: source.generation,
            modelID: PeopleFixture.model.modelID, mode: .suggested)
          XCTAssertEqual(try f.history.mergeContradictions(source: source.id, target: target.id), 1)

          crash(f, scope: .merge, step: step, phase: phase)
          XCTAssertThrowsError(try co.mergePeople(source: source.id, into: target.id), label) {
            XCTAssertTrue($0 is Crash, label)
          }
          XCTAssertThrowsError(
            try co.assignManual(
              recording: d.id, slot: "2", person: target.id, layoutHash: d.layout),
            "The target is blocked too: \(label)"
          ) { XCTAssertEqual($0 as? VoiceLinkError, .blocked, label) }

          try f.restart()
          XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1, label)
          func rows(_ id: UUID) throws -> [String] {
            try f.history.assignments(for: id).map {
              "\($0.speakerSlot):\($0.kind.rawValue):\($0.personID == target.id ? "target" : "other")"
            }
          }
          XCTAssertEqual(
            try rows(a.id), ["1:manual_assign:target", "2:manual_reject:target"], label)
          XCTAssertEqual(try rows(b.id), [], label)
          XCTAssertEqual(try rows(c.id), ["1:manual_assign:target"], label)
          XCTAssertEqual(try rows(d.id), [], label)
          XCTAssertNil(try f.coordinator.people().person(id: source.id), label)
          XCTAssertNotNil(try f.coordinator.people().person(id: target.id), label)
          XCTAssertEqual(try f.history.assignmentRows(person: source.id), 0, label)
        }
      }
    }

    func testMergeReturnsTheContradictionCountAndRefusesSourcesWithSamples() throws {
      let f = try PeopleFixture()
      let people = try f.people()
      let source = try people.createPerson(name: "Dup")
      let target = try people.createPerson(name: "Real")
      let a = try f.recording()
      try f.coordinator.assignManual(
        recording: a.id, slot: "1", person: source.id, layoutHash: a.layout)
      try f.coordinator.rejectCandidate(
        recording: a.id, slot: "1", person: target.id, layoutHash: a.layout)
      XCTAssertThrowsError(try f.coordinator.mergePeople(source: source.id, into: source.id)) {
        XCTAssertEqual($0 as? VoiceDataError, .sameProfile)
      }
      _ = try f.addSample(source.id)
      XCTAssertThrowsError(try f.coordinator.mergePeople(source: source.id, into: target.id)) {
        XCTAssertEqual($0 as? VoiceDataError, .mergeSourceHasSamples)
      }
      XCTAssertEqual(try f.history.unfinishedPurges().count, 0)
      let samples = try people.samples(of: source.id)
      for sample in samples { try people.removeSample(sample.id) }
      XCTAssertEqual(try f.coordinator.mergePeople(source: source.id, into: target.id), 1)
    }

    func testDeleteAllFinishesAfterAKillAtEveryStepAndPhase() throws {
      for journal in [PeopleJournalMode.wal, .delete] {
        for removeNames in [false, true] {
          for step in [2, 3, 4] {
            for phase in [PurgePhase.before, .after] {
              let label = "\(journal) removeNames=\(removeNames) step=\(step) \(phase)"
              let s = try scenario(journal: journal)
              let f = s.fixture
              crash(f, scope: .all, step: step, phase: phase)
              XCTAssertThrowsError(
                try f.coordinator.deleteAllVoiceData(removeNames: removeNames), label
              ) {
                XCTAssertTrue($0 is Crash, label)
              }
              XCTAssertThrowsError(
                try f.coordinator.assignManual(
                  recording: s.second.id, slot: "2", person: s.anna.id, layoutHash: s.second.layout),
                "Everybody is blocked: \(label)"
              ) { XCTAssertEqual($0 as? VoiceLinkError, .blocked, label) }

              try f.restart()
              XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1, label)
              XCTAssertEqual(try f.history.assignmentRows(), 0, label)
              XCTAssertEqual(try f.history.unfinishedPurges().count, 0, label)
              XCTAssertFalse(
                FileManager.default.fileExists(
                  atPath: f.peopleDirectory.appendingPathComponent("people.sqlite3").path), label)
              XCTAssertEqual(f.keys.lookup(keyID: PeopleStore.currentKeyID), .absent, label)
              let stored = try XCTUnwrap(try f.history.load(s.first.id))
              XCTAssertEqual(stored.speakerNames["1"], removeNames ? nil : "Anna", label)
              assertNoAnomaly(f, label)
            }
          }
        }
      }
    }

    func testDeleteAllLeavesNoFolderWhenNothingFailed() throws {
      let s = try scenario()
      try s.fixture.coordinator.deleteAllVoiceData(removeNames: true)
      XCTAssertFalse(FileManager.default.fileExists(atPath: s.fixture.peopleDirectory.path))
      let again = try s.fixture.people().createPerson(name: "New")
      XCTAssertEqual(try s.fixture.coordinator.people().people().map(\.id), [again.id])
    }

    func testDeleteAllDoesNotFinishWhileTheKeyRecordSurvives() throws {
      final class Stubborn: VoiceKeyProvider, @unchecked Sendable {
        func lookup(keyID: String) -> VoiceKeyLookup { .found(Data(repeating: 1, count: 32)) }
        func create(keyID: String) throws -> Data { Data(repeating: 1, count: 32) }
        func delete(keyID: String) throws {}
      }
      let s = try scenario()
      let f = s.fixture
      let coordinator = VoiceDataCoordinator(
        directory: f.peopleDirectory, history: f.history, keyProvider: Stubborn(),
        sealer: TestSealer())
      XCTAssertThrowsError(try coordinator.deleteAllVoiceData(removeNames: false)) {
        XCTAssertEqual($0 as? VoiceDataError, .keyStillPresent)
      }
      XCTAssertEqual(try f.history.unfinishedPurges().count, 1, "The row stays so the step repeats")
    }

    func testDeleteAllWithADeniedKeyStoreKeepsTheRowAndFinishesLater() throws {
      let s = try scenario()
      let f = s.fixture
      f.keys.force(.denied)
      XCTAssertThrowsError(try f.coordinator.deleteAllVoiceData(removeNames: true)) {
        XCTAssertEqual($0 as? VoiceKeyError, .denied)
      }
      XCTAssertEqual(try f.history.unfinishedPurges().first?.step, 3)
      f.keys.force(nil)
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertEqual(f.keys.lookup(keyID: PeopleStore.currentKeyID), .absent)
    }

    private func session(_ f: PeopleFixture, _ id: UUID) throws -> (
      draft: FileTranscript, base: [String: String], layout: String
    ) {
      let draft = try XCTUnwrap(try f.history.load(id))
      return (draft, draft.speakerNames, try XCTUnwrap(try f.history.layoutHash(for: id)))
    }

    private func save(
      _ f: PeopleFixture, _ id: UUID,
      _ open: (draft: FileTranscript, base: [String: String], layout: String),
      edit: (inout FileTranscript) -> Void = { _ in }
    ) throws {
      var draft = open.draft
      edit(&draft)
      try f.history.replace(id, transcript: draft, expecting: open.draft)
    }

    func testOpenSessionSavedAfterDeletionNeitherLosesNorBringsBackTheName() throws {
      for removeNames in [false, true] {
        let s = try scenario()
        let f = s.fixture
        let open = try session(f, s.first.id)
        try f.coordinator.deletePerson(s.anna.id, removeNames: removeNames)
        try save(f, s.first.id, open)
        let names = try XCTUnwrap(try f.history.load(s.first.id)).speakerNames
        XCTAssertEqual(names["1"], removeNames ? nil : "Anna", "removeNames=\(removeNames)")
        try save(f, s.first.id, try session(f, s.first.id))
        XCTAssertEqual(
          try XCTUnwrap(try f.history.load(s.first.id)).speakerNames["1"],
          removeNames ? nil : "Anna", "A second save changes nothing")
      }
    }

    func testTheUsersOwnEditOfAnotherSlotIsKeptNextToTheNameWrittenByTheDeletion() throws {
      let s = try scenario()
      let f = s.fixture
      let open = try session(f, s.first.id)
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
      try save(f, s.first.id, open) { $0.speakerNames["2"] = "Bob" }
      let names = try XCTUnwrap(try f.history.load(s.first.id)).speakerNames
      XCTAssertEqual(names, ["1": "Anna", "2": "Bob"])
    }

    func testTheUsersOwnEditOfTheSlotWinsOverTheNameWrittenByTheDeletion() throws {
      let s = try scenario()
      let f = s.fixture
      let open = try session(f, s.first.id)
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
      try save(f, s.first.id, open) { $0.speakerNames["1"] = "Bob" }
      XCTAssertEqual(try f.history.load(s.first.id)?.speakerNames["1"], "Bob")
    }

    func testTypedTextIsNeverReplacedByTheProfileName() throws {
      let s = try scenario(names: ["1": "Typed by user"])
      let f = s.fixture
      let open = try session(f, s.first.id)
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
      XCTAssertEqual(try f.history.load(s.first.id)?.speakerNames["1"], "Typed by user")
      try save(f, s.first.id, open)
      XCTAssertEqual(try f.history.load(s.first.id)?.speakerNames["1"], "Typed by user")
    }

    func testNameIsNotCarriedToANewVoiceAfterRediarization() throws {
      let s = try scenario()
      let f = s.fixture
      var changed = try XCTUnwrap(try f.history.load(s.first.id))
      changed.segments.append(TranscriptSegment(start: 3, end: 4, text: "New", speakerID: "2"))
      try f.history.replace(s.first.id, transcript: changed)
      XCTAssertTrue(try f.history.assignments(for: s.first.id).allSatisfy(\.stale))
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
      XCTAssertNil(try f.history.load(s.first.id)?.speakerNames["1"])
      XCTAssertEqual(try f.history.assignmentRows(person: s.anna.id), 0)
    }

    func testNameStaysUnwrittenWhenTheLayoutDiffersFromTheLinkEvenIfNotMarkedStale() throws {
      let s = try scenario()
      let f = s.fixture
      var db: OpaquePointer?
      sqlite3_open(f.historyURL.path, &db)
      sqlite3_exec(
        db,
        "UPDATE recording_segments SET end=1.5 WHERE recording_id='\(s.first.id.uuidString)' AND seq=1",
        nil, nil, nil)
      sqlite3_close(db)
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
      XCTAssertNil(try f.history.load(s.first.id)?.speakerNames["1"])
    }

    func testAKillBetweenRecordingsDoesNotWriteANameTwiceOrLoseOne() throws {
      let s = try scenario()
      let f = s.fixture
      let third = try f.recording()
      try f.coordinator.assignManual(
        recording: third.id, slot: "1", person: s.anna.id, layoutHash: third.layout)
      let seen = Collector()
      f.history.purgeStepHook = { name, index in
        guard name == "unlink" else { return }
        seen.add("\(name)\(index)")
        if index == 0 { throw Crash() }
      }
      XCTAssertThrowsError(try f.coordinator.deletePerson(s.anna.id, removeNames: false))
      try f.restart()
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      for id in [s.first.id, third.id] {
        XCTAssertEqual(try f.history.load(id)?.speakerNames["1"], "Anna")
      }
      XCTAssertEqual(try f.history.assignmentRows(person: s.anna.id), 0)
      XCTAssertEqual(seen.all.first, "unlink0")
    }

    func testNoWriteForACoveredPersonGetsThroughDuringAnyStep() throws {
      for scope in [PurgeScope.person, .samples, .merge, .all] {
        let s = try scenario()
        let f = s.fixture
        let people = try f.coordinator.people()
        let other = try people.createPerson(name: "Other")
        let results = Collector()
        let run = try f.history.beginMatchingRun(
          recording: s.second.id, slot: "2", modelID: PeopleFixture.model.modelID)
        f.coordinator.competingWrite = { stepScope, step in
          func note(_ label: String, _ body: () throws -> Void) {
            do {
              try body()
              results.add("\(stepScope) step \(step): \(label) was written")
            } catch VoiceLinkError.blocked {
              results.add("blocked")
            } catch {
              results.add("\(stepScope) step \(step): \(label) failed with \(error)")
            }
          }
          let target = scope == .merge ? other.id : s.anna.id
          for person in scope == .merge ? [s.anna.id, other.id] : [target] {
            note("manual") {
              try f.coordinator.assignManual(
                recording: s.second.id, slot: "2", person: person, layoutHash: s.second.layout)
            }
            note("reject") {
              try f.coordinator.rejectCandidate(
                recording: s.second.id, slot: "2", person: person, layoutHash: s.second.layout)
            }
            note("auto") {
              try f.coordinator.commitAutoResult(
                run, person: person, expectedGeneration: 0,
                modelID: PeopleFixture.model.modelID, mode: .applied)
            }
          }
        }
        switch scope {
        case .person: try f.coordinator.deletePerson(s.anna.id, removeNames: false)
        case .samples: try f.coordinator.revokeSample(s.sample.id)
        case .merge:
          let rows = try people.samples(of: s.anna.id)
          for sample in rows { try people.removeSample(sample.id) }
          try f.coordinator.mergePeople(source: s.anna.id, into: other.id)
        case .all: try f.coordinator.deleteAllVoiceData(removeNames: false)
        }
        XCTAssertGreaterThan(results.all.count, 0, "\(scope)")
        XCTAssertTrue(results.all.allSatisfy { $0 == "blocked" }, "\(scope): \(results.all)")
      }
    }

    func testAnotherProcessHoldingTheLockStopsOurStepsButNotTheBlock() throws {
      let python = "/usr/bin/python3"
      try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: python), "No python3")
      let s = try scenario()
      let f = s.fixture
      let row = try f.history.beginPurge(scope: .person, person: s.anna.id, removeNames: false)
      let process = Process()
      process.executableURL = URL(fileURLWithPath: python)
      process.arguments = [
        "-I", "-c",
        "import fcntl,sys\nh=open(sys.argv[1],'a+')\nfcntl.flock(h,fcntl.LOCK_EX)\nprint('locked',flush=True)\nsys.stdin.read()",
        PeopleDirectory.lockURL(for: f.peopleDirectory).path,
      ]
      let input = Pipe()
      let output = Pipe()
      process.standardInput = input
      process.standardOutput = output
      try process.run()
      defer {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
      }
      XCTAssertEqual(
        String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
          .trimmingCharacters(in: .whitespacesAndNewlines),
        "locked")

      let outcome = try f.coordinator.resumePendingPurges()
      XCTAssertEqual(outcome, ResumeOutcome(resumed: 0, deferred: true))
      XCTAssertEqual(try f.history.unfinishedPurges().first?.step, row.step, "No step was repeated")
      XCTAssertNotNil(try f.coordinator.people().person(id: s.anna.id))
      XCTAssertThrowsError(try f.coordinator.revokeSample(s.sample.id)) {
        XCTAssertEqual($0 as? VoiceDataError, .anotherProcessIsPurging)
        XCTAssertTrue(VoiceDataCoordinator.isRetryable($0))
      }
      XCTAssertEqual(try f.history.unfinishedPurges().count, 1, "A refused start leaves no row")
      XCTAssertThrowsError(
        try f.coordinator.assignManual(
          recording: s.second.id, slot: "2", person: s.anna.id, layoutHash: s.second.layout)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .blocked) }

      try input.fileHandleForWriting.close()
      process.waitUntilExit()
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertNil(try f.coordinator.people().person(id: s.anna.id))
      XCTAssertEqual(try f.history.load(s.first.id)?.speakerNames["1"], "Anna")
    }

    func testBusyPeopleDatabaseKeepsTheJournalStepAndTheOperationRepeats() throws {
      let s = try scenario(busyTimeoutMillis: 30)
      let f = s.fixture
      var blocker: OpaquePointer?
      let path = f.peopleDirectory.appendingPathComponent("people.sqlite3").path
      XCTAssertEqual(sqlite3_open_v2(path, &blocker, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
      defer { sqlite3_close(blocker) }
      XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)

      XCTAssertThrowsError(try f.coordinator.deletePerson(s.anna.id, removeNames: false)) {
        XCTAssertTrue(VoiceDataCoordinator.isRetryable($0), "\($0)")
      }
      XCTAssertEqual(try f.history.unfinishedPurges().map(\.step), [1], "The step is not lost")
      XCTAssertEqual(try f.history.assignmentRows(person: s.anna.id), 3, "Nothing was cleaned yet")
      XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
      XCTAssertEqual(try f.coordinator.resumePendingPurges().resumed, 1)
      XCTAssertNil(try f.coordinator.people().person(id: s.anna.id))
    }

    func testBusyHistoryDatabaseGivesARetryableError() throws {
      let s = try scenario()
      let f = s.fixture
      var blocker: OpaquePointer?
      XCTAssertEqual(
        sqlite3_open_v2(f.historyURL.path, &blocker, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
      defer { sqlite3_close(blocker) }
      XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
      XCTAssertThrowsError(try f.coordinator.deletePerson(s.anna.id, removeNames: false)) {
        XCTAssertTrue(VoiceDataCoordinator.isRetryable($0), "\($0)")
      }
      XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
      XCTAssertNotNil(try f.coordinator.people().person(id: s.anna.id), "Nothing was deleted")
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
    }

    func testAWriteThatGotPastTheBlockIsCleanedAndCountedWithoutIdentifiers() throws {
      let s = try scenario()
      let f = s.fixture
      f.coordinator.faultInjection = { scope, step, phase in
        guard scope == .person, step == 5, phase == .before else { return }
        var db: OpaquePointer?
        sqlite3_open(f.historyURL.path, &db)
        sqlite3_exec(
          db,
          """
          INSERT INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,layout_hash,created_at)
          VALUES('\(s.second.id.uuidString)','2','\(s.anna.id.uuidString)','manual_reject','x',0)
          """, nil, nil, nil)
        sqlite3_close(db)
      }
      try f.coordinator.deletePerson(s.anna.id, removeNames: false)
      XCTAssertEqual(try f.history.assignmentRows(person: s.anna.id), 0)
      let anomalies = f.events.all.filter { $0.hasPrefix("people_purge_anomaly") }
      XCTAssertEqual(anomalies, ["people_purge_anomaly count=1"])
    }

    func testLinksToPeopleMissingFromTheRestoredFolderAreCleanedAtStart() throws {
      let s = try scenario(names: [:])
      let f = s.fixture
      let bruno = try f.coordinator.people().createPerson(name: "Bruno")
      let third = try f.recording()
      try f.coordinator.assignManual(
        recording: third.id, slot: "1", person: bruno.id, layoutHash: third.layout)
      f.coordinator.closePeople()
      try FileManager.default.removeItem(at: f.peopleDirectory)
      try f.restart()
      _ = try f.coordinator.people()
      let outcome = try f.coordinator.reconcileOrphanedAssignments()
      XCTAssertEqual(outcome, ReconcileOutcome(autoRemoved: 1, linksRemoved: 3))
      XCTAssertEqual(try f.history.assignmentRows(), 0)
      XCTAssertEqual(
        try f.history.load(s.first.id)?.speakerNames, [:], "No name appears from nowhere")
    }

    func testReconcileLeavesKnownPeopleAndRowsOfARunningPurgeAlone() throws {
      let s = try scenario()
      let f = s.fixture
      XCTAssertEqual(
        try f.coordinator.reconcileOrphanedAssignments(),
        ReconcileOutcome(autoRemoved: 0, linksRemoved: 0))
      XCTAssertEqual(try f.history.assignmentRows(person: s.anna.id), 3)
      _ = try f.history.beginPurge(scope: .all, person: nil, removeNames: false)
      f.coordinator.closePeople()
      try FileManager.default.removeItem(at: f.peopleDirectory)
      try f.restart()
      XCTAssertEqual(
        try f.coordinator.reconcileOrphanedAssignments(),
        ReconcileOutcome(autoRemoved: 0, linksRemoved: 0))
      XCTAssertEqual(
        try f.history.assignmentRows(person: s.anna.id), 3, "The journal owns these rows")
    }

    func testNoMarkerReachesLogsExportsOrHistoryFilesUnlessThePolicyAllowsIt() throws {
      let fixture = try PeopleFixture()
      let people = try fixture.people()
      let person = try people.createPerson(name: "MARKER-PROFILE-NAME")
      let vector: [Float] = [0.31415, 0.27182, 0.16180, 0.14142]
      let sample = try people.addSample(
        person: person.id, modelID: PeopleFixture.model.modelID, vector: vector,
        netSpeechSeconds: 9, source: .microphone, consent: PeopleFixture.consent)
      let first = try fixture.recording(names: ["2": "MARKER-TYPED-NAME"])
      try fixture.coordinator.assignManual(
        recording: first.id, slot: "1", person: person.id, layoutHash: first.layout)
      fixture.keys.force(.unavailable)
      _ = try? people.vector(of: sample.id)
      fixture.keys.force(.denied)
      _ = try? fixture.coordinator.deleteAllVoiceData(removeNames: true)
      fixture.keys.force(nil)
      try fixture.coordinator.resumePendingPurges()
      let key = Data(repeating: 7, count: 32)
      XCTAssertEqual(key.count, 32)

      let stored = try XCTUnwrap(try fixture.history.load(first.id))
      let json = String(decoding: try stored.json(), as: UTF8.self)
      var texts = [json, fixture.events.all.joined(separator: "\n")]
      for suffix in ["", "-wal"] {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: fixture.historyURL.path + suffix))
        {
          texts.append(String(decoding: data, as: UTF8.self))
        }
      }
      for (index, text) in texts.enumerated() {
        var markers = ["MARKER-PROFILE-NAME", "0.31415", "0.27182"]
        if index < 2 { markers += [person.id.uuidString, sample.id.uuidString] }
        for marker in markers {
          XCTAssertFalse(text.contains(marker), "Found \(marker) in text \(index)")
        }
      }
      XCTAssertTrue(json.contains("MARKER-TYPED-NAME"), "Typed names are record content")
    }
  }
#endif
