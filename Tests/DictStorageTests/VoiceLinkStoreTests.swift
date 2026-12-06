import CSQLite
import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

final class VoiceLinkStoreTests: XCTestCase {
  private var folder: URL!
  private var store: RecordingStore!
  private let anna = UUID()
  private let boris = UUID()

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    store = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
  }

  override func tearDownWithError() throws {
    store = nil
    try? FileManager.default.removeItem(at: folder)
  }

  private func document() -> FileTranscript {
    var document = FileTranscript(source: "Meeting", duration: 4)
    document.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Hello there", speakerID: "1", channel: "system"),
      TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
      TranscriptSegment(start: 2, end: 3, text: "How are you", speakerID: "1"),
    ]
    document.speakerNames = ["1": "Typed"]
    return document
  }

  private func saved() throws -> (id: UUID, layout: String) {
    let id = try store.create(document(), category: .meeting)
    return (id, try XCTUnwrap(try store.layoutHash(for: id)))
  }

  private func kinds(_ id: UUID, slot: String = "1") throws -> [String] {
    try store.assignments(for: id).filter { $0.speakerSlot == slot }.map {
      "\($0.kind.rawValue):\($0.personID == anna ? "anna" : "boris")"
    }.sorted()
  }

  private func confirmAll(_ id: UUID) throws {
    let layout = try XCTUnwrap(try store.layoutHash(for: id))
    let rows = try store.assignments(for: id).filter { $0.kind != .auto }
    for slot in Set(rows.map(\.speakerSlot)) {
      let waiting = rows.filter {
        $0.speakerSlot == slot && ($0.stale || $0.layoutHash != layout)
      }
      try store.confirmStaleAssignments(
        recording: id, slot: slot, layoutHash: layout, expecting: Set(waiting.map(\.pendingKey)),
        person: { _ in .eligible })
    }
  }

  private func rawExec(_ sql: String) -> Int32 {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    sqlite3_open(folder.appendingPathComponent("recordings.sqlite3").path, &db)
    sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil)
    return sqlite3_exec(db, sql, nil, nil, nil)
  }

  func testUsingTheHistoryNeverCreatesAPeopleFolderOrKey() throws {
    let (id, layout) = try saved()
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    try store.delete(id)
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    XCTAssertFalse(names.contains("People"), "\(names)")
    XCTAssertTrue(names.allSatisfy { $0.hasPrefix("recordings.sqlite3") }, "\(names)")
  }

  func testLayoutHashIgnoresTextAndOrderButNotSlotsOrRanges() throws {
    let base = document().segments
    let hash = SpeakerLayout.hash(of: base)
    var edited = base
    edited[0] = TranscriptSegment(start: 0, end: 1, text: "Another text", speakerID: "1")
    XCTAssertEqual(SpeakerLayout.hash(of: edited), hash)
    XCTAssertEqual(SpeakerLayout.hash(of: base.reversed()), hash)
    var moved = base
    moved[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
    XCTAssertNotEqual(SpeakerLayout.hash(of: moved), hash)
    var renamed = base
    renamed[1] = TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "3")
    XCTAssertNotEqual(SpeakerLayout.hash(of: renamed), hash)
    XCTAssertNil(try store.layoutHash(for: UUID()))
  }

  func testAssignmentNeverChangesSegmentsAndOnlyOneManualRowPerSlot() throws {
    let (id, layout) = try saved()
    let before = try XCTUnwrap(try store.load(id))
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    try store.assignManual(recording: id, slot: "1", person: boris, layoutHash: layout)
    XCTAssertEqual(try kinds(id), ["manual_assign:boris"])
    XCTAssertEqual(try store.load(id), before, "Text, times, slots and names must stay the same")
    XCTAssertNotEqual(
      rawExec(
        """
        INSERT INTO speaker_assignments(recording_id,speaker_slot,person_id,kind,layout_hash,created_at)
        VALUES('\(id.uuidString)','1','\(anna.uuidString)','manual_assign','\(layout)',0)
        """), SQLITE_OK, "A second manual_assign for one slot must be refused")
  }

  func testRejectsAreOnePerCandidateAndAssigningTheRejectedPersonClearsIt() throws {
    let (id, layout) = try saved()
    try store.rejectCandidate(recording: id, slot: "1", person: anna, layoutHash: layout)
    try store.rejectCandidate(recording: id, slot: "1", person: boris, layoutHash: layout)
    try store.rejectCandidate(recording: id, slot: "1", person: boris, layoutHash: layout)
    XCTAssertEqual(try kinds(id), ["manual_reject:anna", "manual_reject:boris"])
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    XCTAssertEqual(try kinds(id), ["manual_assign:anna", "manual_reject:boris"])
  }

  func testRejectingASuggestionDropsItAndResetClearsTheSlotAndRaisesTheVersion() throws {
    let (id, layout) = try saved()
    let run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(run, person: anna, mode: .suggested, personEligible: { true })
    XCTAssertEqual(try kinds(id), ["auto:anna"])
    XCTAssertEqual(try store.assignments(for: id).first?.mode, .suggested)
    let version = try store.slotState(id, slot: "1").version
    try store.rejectCandidate(recording: id, slot: "1", person: anna, layoutHash: layout)
    XCTAssertEqual(try kinds(id), ["manual_reject:anna"])
    XCTAssertGreaterThan(try store.slotState(id, slot: "1").version, version)

    try store.assignManual(recording: id, slot: "1", person: boris, layoutHash: layout)
    let beforeReset = try store.slotState(id, slot: "1").version
    try store.resetSlot(recording: id, slot: "1", layoutHash: layout)
    XCTAssertEqual(try kinds(id), [])
    XCTAssertEqual(try store.slotState(id, slot: "1").version, beforeReset + 1)
    XCTAssertEqual(try store.load(id)?.speakerNames["1"], "Typed", "Reset keeps typed names")
  }

  func testManualWritesCheckTheLayoutSlotAndPerson() throws {
    let (id, layout) = try saved()
    XCTAssertThrowsError(
      try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: "other")
    ) { XCTAssertEqual($0 as? VoiceLinkError, .layoutMismatch) }
    XCTAssertThrowsError(
      try store.assignManual(recording: id, slot: "9", person: anna, layoutHash: layout)
    ) { XCTAssertEqual($0 as? VoiceLinkError, .slotMissing) }
    XCTAssertThrowsError(
      try store.assignManual(
        recording: UUID(), slot: "1", person: anna, layoutHash: layout)
    ) { XCTAssertEqual($0 as? VoiceLinkError, .recordingMissing) }
    XCTAssertThrowsError(
      try store.assignManual(
        recording: id, slot: "1", person: anna, layoutHash: layout, personEligible: { false })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
    XCTAssertEqual(try store.assignments(for: id).count, 0)
  }

  func testDeletingARecordingRemovesItsLinks() throws {
    let (id, layout) = try saved()
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    try store.delete(id)
    XCTAssertEqual(try store.assignmentRows(), 0)
  }

  func testResultAfterResetIsRejected() throws {
    let (id, layout) = try saved()
    let run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.resetSlot(recording: id, slot: "1", layoutHash: layout)
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: anna, mode: .applied, personEligible: { true })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.slotChanged)) }
    XCTAssertEqual(try store.assignments(for: id).count, 0)
  }

  func testResultAfterANewerRunIsRejectedWhateverTheFinishingOrder() throws {
    let (id, _) = try saved()
    let first = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    let second = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(second, person: boris, mode: .applied, personEligible: { true })
    XCTAssertThrowsError(
      try store.commitAutoResult(first, person: anna, mode: .applied, personEligible: { true })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.runSuperseded)) }
    XCTAssertEqual(try kinds(id), ["auto:boris"])
  }

  func testResultAfterANewLayoutIsRejected() throws {
    let (id, _) = try saved()
    let run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    var changed = try XCTUnwrap(try store.load(id))
    changed.segments[1] = TranscriptSegment(start: 1, end: 2.4, text: "Hi", speakerID: "2")
    try store.replace(id, transcript: changed)
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: anna, mode: .applied, personEligible: { true })
    ) { error in
      guard case .resultRejected = error as? VoiceLinkError else { return XCTFail("\(error)") }
    }
    XCTAssertEqual(try store.assignments(for: id).count, 0)
  }

  func testARunDoesNotStartForAnotherLayoutThanTheCallerRead() throws {
    let (id, layout) = try saved()
    XCTAssertThrowsError(
      try store.beginMatchingRun(
        recording: id, slot: "1", modelID: "m", expectedLayoutHash: layout + "x")
    ) { XCTAssertEqual($0 as? VoiceLinkError, .layoutMismatch) }
    XCTAssertEqual(
      try store.beginMatchingRun(recording: id, slot: "1", modelID: "m", expectedLayoutHash: layout)
        .layoutHash, layout)
  }

  func testARunDoesNotStartForAnotherAudioThanTheCallerRead() throws {
    let (id, _) = try saved()
    try store.setAudioReference(id: id, name: "a.wav")
    XCTAssertThrowsError(
      try store.beginMatchingRun(
        recording: id, slot: "1", modelID: "m", expectedAudioFile: "b.wav")
    ) { XCTAssertEqual($0 as? VoiceLinkError, .layoutMismatch) }
    let run = try store.beginMatchingRun(
      recording: id, slot: "1", modelID: "m", expectedAudioFile: "a.wav")
    XCTAssertEqual(run.audioFile, "a.wav")
  }

  func testResultAfterTheAudioReferenceChangedIsRejected() throws {
    let (id, _) = try saved()
    try store.setAudioReference(id: id, name: "a.wav")
    let run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.setAudioReference(id: id, name: "b.wav")
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: anna, mode: .suggested, personEligible: { true })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.layoutChanged)) }
    XCTAssertThrowsError(try store.clearAutoResult(run)) {
      XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.layoutChanged))
    }
  }

  func testAnAnswerToASuggestionNeedsTheRunThatWroteIt() throws {
    let (id, layout) = try saved()
    let run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(run, person: anna, mode: .suggested, personEligible: { true })
    XCTAssertThrowsError(
      try store.assignManual(
        recording: id, slot: "1", person: anna, layoutHash: layout, suggestionRun: "old")
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.runSuperseded)) }
    XCTAssertThrowsError(
      try store.rejectCandidate(
        recording: id, slot: "1", person: anna, layoutHash: layout, suggestionRun: "old")
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.runSuperseded)) }
    XCTAssertEqual(try kinds(id), ["auto:anna"], "A refused answer changes nothing")
    try store.assignManual(
      recording: id, slot: "1", person: anna, layoutHash: layout, suggestionRun: run.runID)
    XCTAssertEqual(try kinds(id), ["manual_assign:anna"])
  }

  func testAnAnswerToANewerSuggestionOfAnotherPersonIsRefused() throws {
    let (id, layout) = try saved()
    let first = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(first, person: anna, mode: .suggested, personEligible: { true })
    let second = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(second, person: boris, mode: .suggested, personEligible: { true })
    XCTAssertThrowsError(
      try store.rejectCandidate(
        recording: id, slot: "1", person: anna, layoutHash: layout, suggestionRun: first.runID)
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.runSuperseded)) }
    XCTAssertEqual(try kinds(id), ["auto:boris"])
  }

  func testResultNeverOverridesManualChoices() throws {
    let (id, layout) = try saved()
    try store.rejectCandidate(recording: id, slot: "1", person: anna, layoutHash: layout)
    var run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: anna, mode: .applied, personEligible: { true })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.manualChoiceExists)) }
    try store.commitAutoResult(run, person: boris, mode: .applied, personEligible: { true })
    try store.assignManual(recording: id, slot: "1", person: boris, layoutHash: layout)
    run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: anna, mode: .applied, personEligible: { true })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.manualChoiceExists)) }
  }

  func testAcceptedResultKeepsTheVersionAndReplacesTheEarlierAutoRow() throws {
    let (id, _) = try saved()
    var run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(run, person: anna, mode: .suggested, personEligible: { true })
    let version = try store.slotState(id, slot: "1").version
    run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    try store.commitAutoResult(run, person: boris, mode: .applied, personEligible: { true })
    XCTAssertEqual(try kinds(id), ["auto:boris"])
    XCTAssertEqual(try store.slotState(id, slot: "1").version, version)
  }

  func testPersonCheckFailureRejectsTheResult() throws {
    let (id, _) = try saved()
    let run = try store.beginMatchingRun(recording: id, slot: "1", modelID: "m")
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: anna, mode: .applied, personEligible: { false })
    ) { XCTAssertEqual($0 as? VoiceLinkError, .resultRejected(.personNotEligible)) }
  }

  func testSavingAnotherLayoutDropsAutoAndMarksManualRowsStale() throws {
    let (id, layout) = try saved()
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    try store.rejectCandidate(recording: id, slot: "2", person: boris, layoutHash: layout)
    let run = try store.beginMatchingRun(recording: id, slot: "2", modelID: "m")
    try store.commitAutoResult(run, person: anna, mode: .suggested, personEligible: { true })
    let version = try store.slotState(id, slot: "1").version

    var changed = try XCTUnwrap(try store.load(id))
    changed.segments.append(TranscriptSegment(start: 3, end: 4, text: "More", speakerID: "2"))
    try store.replace(id, transcript: changed)

    let rows = try store.assignments(for: id)
    XCTAssertEqual(rows.filter { $0.kind == .auto }.count, 0)
    XCTAssertEqual(rows.filter { $0.kind != .auto }.map(\.stale), [true, true])
    XCTAssertGreaterThan(try store.slotState(id, slot: "1").version, version)
    try confirmAll(id)
    XCTAssertEqual(try store.assignments(for: id).map(\.stale), [false, false])
    XCTAssertEqual(
      try store.assignments(for: id).map(\.layoutHash),
      Array(repeating: try XCTUnwrap(try store.layoutHash(for: id)), count: 2))
  }

  func testSavingTheSameLayoutKeepsEveryRow() throws {
    let (id, layout) = try saved()
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    var edited = try XCTUnwrap(try store.load(id))
    edited.segments[0] = TranscriptSegment(start: 0, end: 1, text: "New words", speakerID: "1")
    try store.replace(id, transcript: edited)
    let rows = try store.assignments(for: id)
    XCTAssertEqual(rows.map(\.stale), [false])
    XCTAssertEqual(rows.first?.layoutHash, layout)
  }

  func testSaveConflictsWhenAnotherWriterChangedTheLayoutAfterTheLoad() throws {
    let (id, _) = try saved()
    let opened = try XCTUnwrap(try store.load(id))
    var other = opened
    other.segments.append(TranscriptSegment(start: 3, end: 4, text: "Late", speakerID: "2"))
    try store.replace(id, transcript: other)
    XCTAssertThrowsError(try store.replace(id, transcript: opened, expecting: opened)) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .conflict)
    }
  }

  func testSaveTakesTheNamesOfTheSessionWhenItBringsANewLayout() throws {
    let (id, _) = try saved()
    let opened = try XCTUnwrap(try store.load(id))
    var draft = opened
    draft.segments[1] = TranscriptSegment(start: 1, end: 2.2, text: "Hi", speakerID: "2")
    draft.speakerNames = ["2": "After diarization"]
    try store.replace(id, transcript: draft, expecting: opened)
    XCTAssertEqual(try store.load(id)?.speakerNames, ["2": "After diarization"])
  }

  func testSaveStillConflictsOnATextChangeEvenWhenOnlyNamesMayDiffer() throws {
    let (id, _) = try saved()
    let opened = try XCTUnwrap(try store.load(id))
    var other = opened
    other.segments[0] = TranscriptSegment(
      start: 0, end: 1, text: "Edited elsewhere", speakerID: "1")
    other.speakerNames = ["1": "Other name"]
    try store.replace(id, transcript: other)
    XCTAssertThrowsError(try store.replace(id, transcript: opened, expecting: opened))
  }

  func testNameWrittenAfterTheLoadIsKeptByAnUnchangedSlotThroughTheHistoryEntryPoint() throws {
    let (id, _) = try saved()
    let history = RecordingHistory(repository: { [store] in store! })
    let opened = try XCTUnwrap(try store.load(id))
    var other = opened
    other.speakerNames["2"] = "Written later"
    try store.replace(id, transcript: other)
    var draft = HistoryDraft(id: id, document: opened)
    draft.editSegment(0, text: "Typed words")
    XCTAssertTrue(try history.saveDraft(draft, expecting: opened))
    let saved = try XCTUnwrap(try store.load(id))
    XCTAssertEqual(saved.speakerNames["2"], "Written later")
    XCTAssertEqual(saved.segments[0].text, "Typed words")
  }

  func testSaveWithoutAnyLinkBehavesAsBefore() throws {
    let (id, _) = try saved()
    var draft = try XCTUnwrap(try store.load(id))
    draft.speakerNames = ["1": "Edited"]
    try store.replace(id, transcript: draft)
    XCTAssertEqual(try store.load(id)?.speakerNames, ["1": "Edited"])
    XCTAssertEqual(try store.assignmentRows(), 0)
  }

  func testOrphanedRowsAreCleanedByKindAndKnownPeopleStay() throws {
    let (id, layout) = try saved()
    let ghost = UUID()
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    try store.assignManual(recording: id, slot: "2", person: ghost, layoutHash: layout)
    try store.rejectCandidate(recording: id, slot: "1", person: ghost, layoutHash: layout)
    let run = try store.beginMatchingRun(recording: id, slot: "2", modelID: "m")
    XCTAssertThrowsError(
      try store.commitAutoResult(run, person: ghost, mode: .applied, personEligible: { true }),
      "A manual choice already holds the slot")
    let outcome = try store.removeOrphanedAssignments(isKnown: { $0 == self.anna })
    XCTAssertEqual(outcome.linksRemoved, 2)
    XCTAssertEqual(try kinds(id), ["manual_assign:anna"])
    XCTAssertEqual(try store.load(id)?.speakerNames, ["1": "Typed"], "Typed text stays")
  }

  func testMatchingStartIsBlockedByAnyUnfinishedPurgeAndConfirmSkipsItsPeople() throws {
    let (id, layout) = try saved()
    try store.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    var changed = try XCTUnwrap(try store.load(id))
    changed.segments.append(TranscriptSegment(start: 3, end: 4, text: "More", speakerID: "2"))
    try store.replace(id, transcript: changed)
    let purge = try store.beginPurge(scope: .person, person: anna, removeNames: false)

    XCTAssertThrowsError(try store.beginMatchingRun(recording: id, slot: "2", modelID: "m")) {
      XCTAssertEqual($0 as? VoiceLinkError, .blocked)
    }
    XCTAssertThrowsError(try confirmAll(id)) {
      XCTAssertEqual($0 as? VoiceLinkError, .blocked)
    }
    XCTAssertEqual(
      try store.assignments(for: id).map(\.stale), [true], "A covered person is not confirmed")

    try store.finishPurge(purge.id)
    _ = try store.beginMatchingRun(recording: id, slot: "2", modelID: "m")
    try confirmAll(id)
    XCTAssertEqual(try store.assignments(for: id).map(\.stale), [false])
  }
}
