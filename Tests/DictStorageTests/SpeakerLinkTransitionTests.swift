import Foundation

#if os(macOS)
  import DictApplication
  import DictCore
  import XCTest

  @testable import DictStorage

  final class SpeakerLinkTransitionTests: XCTestCase {
    private var fixture: PeopleFixture!
    private var anna: PersonRecord!
    private var boris: PersonRecord!
    private var recording: (id: UUID, layout: String)!
    private let modelID = PeopleFixture.model.modelID

    override func setUpWithError() throws {
      fixture = try PeopleFixture()
      let people = try fixture.people()
      anna = try people.createPerson(name: "Anna")
      boris = try people.createPerson(name: "Boris")
      recording = try fixture.recording(names: ["1": "Typed"])
    }

    private var history: RecordingStore { fixture.history }
    private var coordinator: VoiceDataCoordinator { fixture.coordinator }

    private func rows(_ slot: String = "1") throws -> [String] {
      try history.assignments(for: recording.id).filter { $0.speakerSlot == slot }.map {
        let who = $0.personID == anna.id ? "anna" : "boris"
        return "\($0.kind.rawValue):\(who)" + ($0.mode.map { ":\($0.rawValue)" } ?? "")
      }.sorted()
    }

    private func version(_ slot: String = "1") throws -> Int {
      try history.slotState(recording.id, slot: slot).version
    }

    private func autoResult(_ person: PersonRecord, mode: AutoMode, slot: String = "1") throws {
      let run = try history.beginMatchingRun(recording: recording.id, slot: slot, modelID: modelID)
      try coordinator.commitAutoResult(
        run, person: person.id, expectedGeneration: person.generation, modelID: modelID,
        mode: mode)
    }

    private func segmentBytes() throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let document = try XCTUnwrap(try history.load(recording.id))
      return try encoder.encode(document)
    }

    func testAcceptingASuggestionMakesItManualAndDropsTheAutoRow() throws {
      try autoResult(boris, mode: .suggested)
      XCTAssertEqual(try rows(), ["auto:boris:suggested"])
      let before = try version()
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      XCTAssertEqual(try rows(), ["manual_assign:boris"])
      XCTAssertGreaterThan(try version(), before)
    }

    func testRejectingAnAppliedPersonLeavesOthersFreeToBeSuggested() throws {
      try autoResult(anna, mode: .applied)
      try coordinator.rejectCandidate(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      XCTAssertEqual(try rows(), ["manual_reject:anna"])
      try autoResult(boris, mode: .suggested)
      XCTAssertEqual(try rows(), ["auto:boris:suggested", "manual_reject:anna"])
      XCTAssertThrowsError(try autoResult(anna, mode: .suggested)) {
        XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.manualChoiceExists))
      }
    }

    func testAssigningAnotherPersonReplacesTheManualLinkAndTheAutoRow() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      XCTAssertEqual(try rows(), ["manual_assign:boris"])
    }

    func testAManualLinkBeatsAnAutomaticOneOnTheSameSlot() throws {
      try autoResult(anna, mode: .applied)
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      XCTAssertEqual(try rows(), ["manual_assign:boris"], "The automatic row is gone")
    }

    func testAResultCalculatedBeforeTheManualChoiceIsRejectedAndTheChoiceStays() throws {
      let run = try history.beginMatchingRun(recording: recording.id, slot: "1", modelID: modelID)
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      XCTAssertThrowsError(
        try coordinator.commitAutoResult(
          run, person: anna.id, expectedGeneration: anna.generation, modelID: modelID,
          mode: .applied)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.slotChanged)) }
      XCTAssertEqual(try rows(), ["manual_assign:boris"])
    }

    func testAResultCalculatedAfterTheManualChoiceNeverReplacesIt() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      let run = try history.beginMatchingRun(recording: recording.id, slot: "1", modelID: modelID)
      XCTAssertThrowsError(
        try coordinator.commitAutoResult(
          run, person: anna.id, expectedGeneration: anna.generation, modelID: modelID,
          mode: .applied)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.manualChoiceExists)) }
      XCTAssertEqual(try rows(), ["manual_assign:boris"])
    }

    func testResetAndConfirmCheckTheLayoutTheUserSawAndTheSlot() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try coordinator.assignManual(
        recording: recording.id, slot: "2", person: boris.id, layoutHash: recording.layout)
      var changed = try XCTUnwrap(try history.load(recording.id))
      changed.segments[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
      try history.replace(recording.id, transcript: changed)
      let now = try XCTUnwrap(try history.layoutHash(for: recording.id))
      let before = try history.assignments(for: recording.id)
      XCTAssertEqual(before.map(\.stale), [true, true])

      XCTAssertThrowsError(
        try history.resetSlot(recording: recording.id, slot: "1", layoutHash: recording.layout)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .layoutMismatch) }
      XCTAssertThrowsError(
        try history.confirmStaleAssignments(
          recording: recording.id, slot: "1", layoutHash: recording.layout, expecting: [],
          person: { _ in .eligible })
      ) { XCTAssertEqual($0 as? VoiceLinkError, .layoutMismatch) }
      XCTAssertThrowsError(
        try history.confirmStaleAssignments(
          recording: recording.id, slot: "9", layoutHash: now, expecting: [],
          person: { _ in .eligible })
      ) { XCTAssertEqual($0 as? VoiceLinkError, .slotMissing) }
      XCTAssertEqual(try history.assignments(for: recording.id), before)

      try history.confirmStaleAssignments(
        recording: recording.id, slot: "1", layoutHash: now,
        expecting: ["manual_assign:\(anna.id.uuidString)"], person: { _ in .eligible })
      XCTAssertEqual(
        try history.assignments(for: recording.id).map { "\($0.speakerSlot):\($0.stale)" },
        ["1:false", "2:true"], "Only the shown slot is confirmed")
      try history.resetSlot(recording: recording.id, slot: "2", layoutHash: now)
      XCTAssertEqual(try rows("2"), [])
    }

    func testConfirmingASetThatChangedSinceItWasShownChangesNothing() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      var changed = try XCTUnwrap(try history.load(recording.id))
      changed.segments[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
      try history.replace(recording.id, transcript: changed)
      let now = try XCTUnwrap(try history.layoutHash(for: recording.id))
      let shown: Set<String> = ["manual_assign:\(anna.id.uuidString)"]
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: now)
      XCTAssertThrowsError(
        try history.confirmStaleAssignments(
          recording: recording.id, slot: "1", layoutHash: now, expecting: shown,
          person: { _ in .eligible })
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.slotChanged)) }
      XCTAssertEqual(try rows(), ["manual_assign:boris"])
    }

    private func waitingLink(_ person: PersonRecord) throws -> String {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: person.id, layoutHash: recording.layout)
      try history.append(
        recording.id, segments: [TranscriptSegment(start: 3, end: 4, text: "Late", speakerID: "2")],
        until: 4)
      return try XCTUnwrap(try history.layoutHash(for: recording.id))
    }

    func testConfirmingAProfileRenamedSinceItWasShownIsRefused() throws {
      let now = try waitingLink(anna)
      let key = "manual_assign:\(anna.id.uuidString)"
      try fixture.people().rename(anna.id, to: "Anya")
      XCTAssertThrowsError(
        try coordinator.confirmStaleAssignments(
          recording: recording.id, slot: "1", layoutHash: now, expecting: [key],
          names: [anna.id: "Anna"])
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
      XCTAssertNotEqual(try history.assignments(for: recording.id).map(\.layoutHash), [now])
      try coordinator.confirmStaleAssignments(
        recording: recording.id, slot: "1", layoutHash: now, expecting: [key],
        names: [anna.id: "Anya"])
      XCTAssertEqual(try history.assignments(for: recording.id).map(\.layoutHash), [now])
    }

    func testConfirmingADisabledProfileIsRefused() throws {
      let now = try waitingLink(anna)
      try fixture.people().setEnabled(anna.id, false)
      XCTAssertThrowsError(
        try coordinator.confirmStaleAssignments(
          recording: recording.id, slot: "1", layoutHash: now,
          expecting: ["manual_assign:\(anna.id.uuidString)"], names: [anna.id: "Anna"])
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
    }

    func testConfirmingALinkToADeletedProfileDropsTheRowAndActivatesNothing() throws {
      let now = try waitingLink(anna)
      try fixture.people().removePerson(anna.id)
      try coordinator.confirmStaleAssignments(
        recording: recording.id, slot: "1", layoutHash: now,
        expecting: ["manual_assign:\(anna.id.uuidString)"], names: [:])
      XCTAssertEqual(try rows(), [])
    }

    func testAnAutoResultIsNotBlockedByAManualLinkOfAnotherLayout() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      try history.append(
        recording.id, segments: [TranscriptSegment(start: 3, end: 4, text: "Late", speakerID: "2")],
        until: 4)
      XCTAssertEqual(try history.assignments(for: recording.id).map(\.stale), [false])
      try autoResult(boris, mode: .suggested)
      XCTAssertTrue(try rows().contains("auto:boris:suggested"))
    }

    func testRejectingTheSamePersonAgainUsesTheCurrentLayoutAndClearsStale() throws {
      try coordinator.rejectCandidate(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      var changed = try XCTUnwrap(try history.load(recording.id))
      changed.segments[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
      try history.replace(recording.id, transcript: changed)
      let now = try XCTUnwrap(try history.layoutHash(for: recording.id))
      XCTAssertEqual(try history.assignments(for: recording.id).map(\.stale), [true])
      try coordinator.rejectCandidate(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: now)
      let after = try history.assignments(for: recording.id)
      XCTAssertEqual(after.map(\.layoutHash), [now])
      XCTAssertEqual(after.map(\.stale), [false])
    }

    func testAPurgeThatEndsBetweenOpeningThePeopleStoreAndTheHistoryWriteWritesNothing() throws {
      let other = VoiceDataCoordinator(
        directory: fixture.peopleDirectory, history: try RecordingStore(url: fixture.historyURL),
        keyProvider: fixture.keys, sealer: TestSealer())
      coordinator.betweenPeopleAndHistory = {
        try? other.deleteAllVoiceData(removeNames: false)
      }
      XCTAssertThrowsError(
        try coordinator.assignManual(
          recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      ) { XCTAssertEqual($0 as? PeopleStoreError, .notFound) }
      XCTAssertEqual(try rows(), [])
    }

    func testARowWrittenForAnotherLayoutWaitsEvenWhenNoRowIsMarkedStale() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try history.append(
        recording.id, segments: [TranscriptSegment(start: 3, end: 4, text: "Late", speakerID: "2")],
        until: 4)
      let now = try XCTUnwrap(try history.layoutHash(for: recording.id))
      XCTAssertNotEqual(now, recording.layout)
      XCTAssertEqual(try history.assignments(for: recording.id).map(\.stale), [false])
      let key = "manual_assign:\(anna.id.uuidString)"
      XCTAssertThrowsError(
        try history.confirmStaleAssignments(
          recording: recording.id, slot: "1", layoutHash: now, expecting: [],
          person: { _ in .eligible })
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.slotChanged)) }
      try history.confirmStaleAssignments(
        recording: recording.id, slot: "1", layoutHash: now, expecting: [key],
        person: { _ in .eligible })
      XCTAssertEqual(try history.assignments(for: recording.id).map(\.layoutHash), [now])
    }

    private func renameFirstSlot(loaded: FileTranscript) throws {
      let run = try history.beginMatchingRun(recording: recording.id, slot: "1", modelID: modelID)
      var renamed = loaded
      renamed.segments = loaded.segments.map {
        $0.speakerID == "1"
          ? TranscriptSegment(start: $0.start, end: $0.end, text: $0.text, speakerID: "me")
          : $0
      }
      try history.renameSlot(run, to: "me", transcript: renamed, expecting: loaded)
    }

    func testARenameDoesNotRestoreALinkThatWasWrittenForAnOlderLayout() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "2", person: anna.id, layoutHash: recording.layout)
      try history.append(
        recording.id, segments: [TranscriptSegment(start: 3, end: 4, text: "Late", speakerID: "2")],
        until: 4)
      XCTAssertEqual(try history.assignments(for: recording.id).map(\.stale), [false])
      try renameFirstSlot(loaded: try XCTUnwrap(try history.load(recording.id)))
      let snapshot = try XCTUnwrap(try history.linksSnapshot(for: recording.id))
      XCTAssertFalse(snapshot.rows.isEmpty)
      XCTAssertTrue(snapshot.rows.allSatisfy { $0.stale || $0.layoutHash != snapshot.layoutHash })
    }

    func testARenameKeepsALinkThatWasCurrentForTheLayoutBeforeIt() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "2", person: anna.id, layoutHash: recording.layout)
      try renameFirstSlot(loaded: try XCTUnwrap(try history.load(recording.id)))
      let snapshot = try XCTUnwrap(try history.linksSnapshot(for: recording.id))
      XCTAssertEqual(snapshot.rows.map(\.stale), [false])
      XCTAssertEqual(snapshot.rows.map(\.layoutHash), [snapshot.layoutHash])
    }

    func testARenameKeepsANameTypedForAnotherSlotAfterTheCopyWasLoaded() throws {
      let loaded = try XCTUnwrap(try history.load(recording.id))
      var typed = loaded
      typed.speakerNames["2"] = "Typed later"
      try history.replace(recording.id, transcript: typed)
      try renameFirstSlot(loaded: loaded)
      let after = try XCTUnwrap(try history.load(recording.id))
      XCTAssertEqual(after.speakerNames["2"], "Typed later")
      XCTAssertEqual(after.segments.map(\.speakerID), ["me", "2", "me"])
    }

    func testTheSnapshotIsOneReadEvenWhenAnotherConnectionCommitsBetweenTheTwoQueries() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      let other = try RecordingStore(url: fixture.historyURL)
      let id = recording.id
      history.afterSnapshotLayoutRead = {
        var changed = try? other.load(id)
        changed?.segments[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
        if let changed { try? other.replace(id, transcript: changed) }
      }
      let snapshot = try XCTUnwrap(try history.linksSnapshot(for: id))
      history.afterSnapshotLayoutRead = nil
      XCTAssertEqual(snapshot.layoutHash, recording.layout)
      XCTAssertEqual(snapshot.rows.map(\.stale), [false], "Rows and layout are from one moment")
      XCTAssertEqual(snapshot.rows.map(\.layoutHash), [recording.layout])
      XCTAssertNotEqual(try history.layoutHash(for: id), recording.layout, "The commit happened")
    }

    func testResetRemovesEveryRowOfTheSlotAndRaisesTheVersionEvenWithNoRows() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try coordinator.rejectCandidate(
        recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      let before = try version()
      try history.resetSlot(recording: recording.id, slot: "1", layoutHash: recording.layout)
      XCTAssertEqual(try rows(), [])
      XCTAssertEqual(try version(), before + 1)
      try history.resetSlot(recording: recording.id, slot: "1", layoutHash: recording.layout)
      XCTAssertEqual(try version(), before + 2, "A reset with no rows is still an action")
      XCTAssertEqual(try history.load(recording.id)?.speakerNames["1"], "Typed")
    }

    func testAResultThatStartedBeforeTheResetIsRejectedAndNothingComesBack() throws {
      let run = try history.beginMatchingRun(recording: recording.id, slot: "1", modelID: modelID)
      try history.resetSlot(recording: recording.id, slot: "1", layoutHash: recording.layout)
      XCTAssertThrowsError(
        try coordinator.commitAutoResult(
          run, person: anna.id, expectedGeneration: anna.generation, modelID: modelID,
          mode: .suggested)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.slotChanged)) }
      XCTAssertEqual(try rows(), [])
    }

    func testADisabledPersonCannotBeLinkedAndAnExistingLinkStays() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try fixture.people().setEnabled(boris.id, false)
      XCTAssertThrowsError(
        try coordinator.assignManual(
          recording: recording.id, slot: "1", person: boris.id, layoutHash: recording.layout)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
      XCTAssertEqual(try rows(), ["manual_assign:anna"])
      try fixture.people().setEnabled(anna.id, false)
      XCTAssertEqual(try rows(), ["manual_assign:anna"], "Turning a profile off keeps its links")
    }

    func testNoActionChangesTextTimesSlotsOrNames() throws {
      let before = try segmentBytes()
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try coordinator.rejectCandidate(
        recording: recording.id, slot: "2", person: boris.id, layoutHash: recording.layout)
      try autoResult(anna, mode: .suggested, slot: "2")
      XCTAssertEqual(try segmentBytes(), before)
      try history.resetSlot(recording: recording.id, slot: "1", layoutHash: recording.layout)
      _ = try coordinator.createPersonAndAssign(
        name: "Clara", recording: recording.id, slot: "2", layoutHash: recording.layout)
      XCTAssertEqual(try segmentBytes(), before, "Text, times, slots and typed names stay as saved")
    }

    func testSavingTheDraftAgainThroughReplaceKeepsTheLinksAndOnlyTheEditedText() throws {
      try coordinator.assignManual(
        recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      try coordinator.rejectCandidate(
        recording: recording.id, slot: "2", person: boris.id, layoutHash: recording.layout)
      let linked = try history.assignments(for: recording.id)
      let store = history
      let facade = RecordingHistory(repository: { store })
      for round in 1...2 {
        let opened = try XCTUnwrap(try history.load(recording.id))
        var draft = HistoryDraft(id: recording.id, document: opened)
        draft.editSegment(0, text: "Edit \(round)")
        XCTAssertTrue(try facade.saveDraft(draft, expecting: opened))
      }
      let saved = try XCTUnwrap(try history.load(recording.id))
      XCTAssertEqual(saved.segments[0].text, "Edit 2")
      XCTAssertEqual(saved.segments.map(\.start), [0, 1, 2])
      XCTAssertEqual(saved.segments.map(\.end), [1, 2, 3])
      XCTAssertEqual(saved.segments.map(\.speakerID), ["1", "2", "1"])
      XCTAssertEqual(saved.speakerNames, ["1": "Typed"])
      XCTAssertEqual(try history.assignments(for: recording.id), linked)
    }

    func testALinkForARecordThatIsNotSavedWritesNothing() throws {
      let stranger = UUID()
      XCTAssertThrowsError(
        try coordinator.assignManual(
          recording: stranger, slot: "1", person: anna.id, layoutHash: recording.layout)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .recordingMissing) }
      XCTAssertThrowsError(
        try coordinator.rejectCandidate(
          recording: stranger, slot: "1", person: anna.id, layoutHash: recording.layout))
      XCTAssertThrowsError(
        try coordinator.createPersonAndAssign(
          name: "Clara", recording: stranger, slot: "1", layoutHash: recording.layout))
      XCTAssertEqual(try history.assignmentRows(), 0)
      XCTAssertEqual(try fixture.people().people().map(\.displayName), ["Anna", "Boris"])
    }

    func testCreatingAProfileFromALinkStoresBothAndNeedsNoKey() throws {
      let clara = try coordinator.createPersonAndAssign(
        name: "  Clara ", recording: recording.id, slot: "2", layoutHash: recording.layout)
      XCTAssertEqual(clara.displayName, "Clara")
      XCTAssertEqual(try fixture.people().person(id: clara.id)?.enabled, true)
      XCTAssertEqual(
        try history.assignments(for: recording.id).map { "\($0.kind.rawValue)" }, ["manual_assign"])
      XCTAssertEqual(try history.assignments(for: recording.id).first?.personID, clara.id)
      XCTAssertEqual(fixture.keys.createCount, 0)
    }

    func testARefusedRequestCreatesNoProfileAndNoFolder() throws {
      let clean = try PeopleFixture()
      let saved = try clean.recording()
      XCTAssertThrowsError(
        try clean.coordinator.createPersonAndAssign(
          name: "Clara", recording: saved.id, slot: "1", layoutHash: "another layout")
      ) { XCTAssertEqual($0 as? VoiceLinkError, .layoutMismatch) }
      XCTAssertThrowsError(
        try clean.coordinator.createPersonAndAssign(
          name: "Clara", recording: saved.id, slot: "9", layoutHash: saved.layout)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .slotMissing) }
      XCTAssertThrowsError(
        try clean.coordinator.createPersonAndAssign(
          name: "   ", recording: saved.id, slot: "1", layoutHash: saved.layout)
      ) { XCTAssertEqual($0 as? PeopleStoreError, .invalid("display_name")) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: clean.peopleDirectory.path))
      XCTAssertEqual(try clean.history.assignmentRows(), 0)
    }

    func testALinkToAPersonWithAnUnfinishedDeletionIsRefused() throws {
      _ = try history.beginPurge(
        scope: .person, person: anna.id, sample: nil, target: nil, removeNames: false,
        expectedImpact: nil)
      XCTAssertThrowsError(
        try coordinator.assignManual(
          recording: recording.id, slot: "1", person: anna.id, layoutHash: recording.layout)
      ) { XCTAssertEqual($0 as? VoiceLinkError, .blocked) }
      XCTAssertEqual(try rows(), [])
    }
  }
#endif
