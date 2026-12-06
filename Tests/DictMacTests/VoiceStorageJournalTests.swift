import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

@testable import DictLocalAI

final class VoiceStorageJournalTests: IsolatedTestCase {
  private struct Setup {
    let journal: MeetingJournal
    let id: UUID
    let session: FileTranscript
    let folder: URL
    let history: RecordingStore
    let coordinator: VoiceDataCoordinator
    let anna: PersonRecord
  }

  private func setup() throws -> Setup {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-journal-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let journal = MeetingJournal(directory: folder)
    var session = FileTranscript(source: "Meeting", duration: 3)
    session.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Hello", speakerID: "1"),
      TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
    ]
    let id = journal.begin(session)
    journal.flush()
    let history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let coordinator = VoiceDataCoordinator(
      directory: PeopleDirectory.url(dataDirectory: folder), history: history,
      keyProvider: InMemoryVoiceKeyProvider(), sealer: AESGCMVoiceSampleSealer())
    let anna = try coordinator.people().createPerson(name: "Anna")
    let layout = try XCTUnwrap(try history.layoutHash(for: id))
    try coordinator.assignManual(recording: id, slot: "1", person: anna.id, layoutHash: layout)
    return Setup(
      journal: journal, id: id, session: session, folder: folder, history: history,
      coordinator: coordinator,
      anna: anna)
  }

  private func deleteAnna(_ s: Setup) throws {
    try s.coordinator.deletePerson(s.anna.id, removeNames: false)
    XCTAssertEqual(try s.history.load(s.id)?.speakerNames["1"], "Anna", "Control: the name moved")
  }

  func testSavingTheMeetingAtItsEndKeepsTheName() throws {
    let s = try setup()
    try deleteAnna(s)
    var finished = s.session
    finished.duration = 3
    finished.complete = true
    try s.journal.save(finished, to: s.id)
    XCTAssertEqual(try s.history.load(s.id)?.speakerNames["1"], "Anna")
  }

  func testTheUsersOwnNameForTheSlotStillWinsInTheMeeting() throws {
    let s = try setup()
    try deleteAnna(s)
    var finished = s.session
    finished.speakerNames["1"] = "Bob"
    try s.journal.save(finished, to: s.id)
    XCTAssertEqual(try s.history.load(s.id)?.speakerNames["1"], "Bob")
  }

  func testResumingAndReplacingSegmentsKeepTheName() throws {
    let s = try setup()
    try deleteAnna(s)
    s.journal.resumeRecord(s.id, with: s.session)
    s.journal.flush()
    XCTAssertEqual(try s.history.load(s.id)?.speakerNames["1"], "Anna", "resumeRecord")
    s.journal.replaceSegments(s.session.segments)
    s.journal.flush()
    XCTAssertEqual(try s.history.load(s.id)?.speakerNames["1"], "Anna", "replaceSegments")
  }

  func testASavedMeetingOpenedAfterARestartKeepsTheNameMovedMeanwhile() throws {
    let s = try setup()
    let reopened = MeetingJournal(directory: s.folder)
    var opened = try XCTUnwrap(try reopened.read(s.id))
    XCTAssertNil(opened.speakerNames["1"], "Control: the session holds no name")
    try deleteAnna(s)
    XCTAssertTrue(opened.editSegmentText(at: 0, text: "Hello again"))
    try reopened.save(opened, to: s.id)
    let stored = try XCTUnwrap(try s.history.load(s.id))
    XCTAssertEqual(stored.speakerNames["1"], "Anna", "The text edit erased the moved name")
    XCTAssertEqual(stored.segments[0].text, "Hello again")
  }

  func testASessionWithAStaleLayoutGetsAConflictInsteadOfOverwriting() throws {
    let s = try setup()
    let reopened = MeetingJournal(directory: s.folder)
    var opened = try XCTUnwrap(try reopened.read(s.id))
    var other = try XCTUnwrap(try s.history.load(s.id))
    other.segments.append(TranscriptSegment(start: 3, end: 4, text: "More", speakerID: "2"))
    try s.history.replace(s.id, transcript: other)
    XCTAssertTrue(opened.editSegmentText(at: 0, text: "Hello again"))
    XCTAssertThrowsError(try reopened.save(opened, to: s.id)) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .conflict)
    }
    XCTAssertEqual(try s.history.load(s.id)?.segments.count, 3, "The newer layout is kept")
  }

  func testSavingARecordTheSessionNeverLoadedIsAConflict() throws {
    let s = try setup()
    let stranger = MeetingJournal(directory: s.folder)
    XCTAssertThrowsError(try stranger.save(s.session, to: s.id)) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .conflict)
    }
  }

  func testAFinishedLiveMeetingConflictsWhenAnotherWriterChangedTheLayoutBeforeTheFirstSave() throws
  {
    let s = try setup()
    var live = s.session
    let id = s.journal.begin(live)
    s.journal.append(
      [TranscriptSegment(start: 2, end: 3, text: "More", speakerID: "1")], until: 3)
    s.journal.finish(duration: 3, complete: true)
    s.journal.flush()
    var other = try XCTUnwrap(try s.history.load(id))
    other.segments.append(TranscriptSegment(start: 3, end: 4, text: "Newer", speakerID: "2"))
    try s.history.replace(id, transcript: other)
    live.segments.append(TranscriptSegment(start: 2, end: 3, text: "Edited", speakerID: "1"))
    XCTAssertThrowsError(try s.journal.save(live, to: id)) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .conflict)
    }
    XCTAssertEqual(try s.history.load(id)?.segments.last?.text, "Newer")
  }
}
