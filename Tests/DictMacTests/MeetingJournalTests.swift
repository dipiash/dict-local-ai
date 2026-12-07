import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

@testable import DictLocalAI

final class MeetingJournalTests: IsolatedTestCase {
  private func withFolder(_ body: (URL) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try body(folder)
  }

  func testJournalCanBeListedEditedAndIndividuallyDeleted() throws {
    try withFolder { folder in
      var document = FileTranscript(source: "Тестовая встреча", duration: 0)
      document.startedAt = Date()
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(document)
      journal.append(
        [TranscriptSegment(start: 0, end: 2, text: "Исходный текст", speakerID: "1")], until: 2)
      journal.finish(duration: 2, complete: true)
      let entries = try journal.saved(retentionDays: RecordingRetention.days, now: Date())
      XCTAssertEqual(entries.count, 1)
      XCTAssertEqual(entries.first?.id, id)
      document = try XCTUnwrap(entries.first?.transcript)
      XCTAssertTrue(document.complete)
      XCTAssertEqual(document.segments.first?.text, "Исходный текст")
      document.speakerNames["1"] = "Анна"
      document.segments[0] = TranscriptSegment(
        start: 0, end: 2, text: "Исправленный текст", speakerID: "1")
      try journal.save(document, to: id)
      let restored = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(restored.speakerNames["1"], "Анна")
      XCTAssertEqual(restored.segments.first?.text, "Исправленный текст")
      let permissions =
        try FileManager.default.attributesOfItem(
          atPath: folder.appendingPathComponent("recordings.sqlite3").path)[.posixPermissions]
        as? NSNumber
      XCTAssertEqual(permissions?.intValue, 0o600)
      try journal.delete(id)
      XCTAssertTrue(try journal.saved(retentionDays: RecordingRetention.days, now: Date()).isEmpty)
    }
  }

  func testFinalWriteResultIsPerRecordGivenOnceAndReadsNothingBack() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(FileTranscript(source: "Test", duration: 0))
      XCTAssertFalse(journal.takeCompleteFinish(id), "not finished yet")
      journal.finish(duration: 2, complete: true)
      XCTAssertFalse(journal.takeCompleteFinish(UUID()), "another record")
      XCTAssertTrue(journal.takeCompleteFinish(id))
      XCTAssertFalse(journal.takeCompleteFinish(id), "the answer is given once")
      let other = MeetingJournal(directory: folder)
      XCTAssertFalse(other.takeCompleteFinish(id))
      XCTAssertThrowsError(try other.save(FileTranscript(source: "Test", duration: 2), to: id))
    }
  }

  func testIncompleteFinalWriteIsNotACompleteSave() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(FileTranscript(source: "Test", duration: 0))
      journal.finish(duration: 2, complete: false)
      XCTAssertFalse(journal.takeCompleteFinish(id))
    }
  }

  func testFinalizationSupersedesProvisionalLabelsOnDisk() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(FileTranscript(source: "Test", duration: 0))
      journal.append(
        [TranscriptSegment(start: 0, end: 3, text: "one", speakerID: nil)], until: 3)
      journal.replaceSegments(
        [TranscriptSegment(start: 0, end: 3, text: "one", speakerID: "1")])
      journal.finish(duration: 3, complete: true)
      let restored = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(restored.segments.count, 1)
      XCTAssertEqual(restored.segments[0].speakerID, "1")
      XCTAssertTrue(restored.complete)
    }
  }

  func testDeleteAllWaitsForPendingWritesAndAllowsNewMeeting() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      journal.begin(FileTranscript(source: "Удаляемая встреча", duration: 0))
      journal.finish(duration: 0, complete: true)
      try journal.deleteAll()
      XCTAssertTrue(try journal.saved(retentionDays: RecordingRetention.days, now: Date()).isEmpty)
      journal.begin(FileTranscript(source: "Новая встреча", duration: 0))
      journal.finish(duration: 0, complete: true)
      XCTAssertEqual(
        try journal.saved(retentionDays: RecordingRetention.days, now: Date()).map(
          \.transcript.source), ["Новая встреча"])
    }
  }

  func testUnfinishedMeetingPreservesPreviouslySavedTranscript() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(FileTranscript(source: "Восстановление", duration: 0))
      journal.append([TranscriptSegment(start: 0, end: 1, text: "Сохранённый текст")], until: 1)
      let restored = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(restored.source, "Восстановление")
      XCTAssertEqual(restored.segments.first?.text, "Сохранённый текст")
      XCTAssertFalse(restored.complete)
    }
  }

  func testAudioLinkIsWrittenToTheRecordAndKeepsItsText() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(FileTranscript(source: "Linked", duration: 0))
      journal.append([TranscriptSegment(start: 0, end: 1, text: "kept")], until: 1)
      XCTAssertNil(try journal.read(id)?.audioFile, "The record starts without a link")
      try journal.linkAudio("closed.m4a", to: id)
      journal.finish(duration: 1, complete: true)
      journal.flush()

      let restored = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(restored.audioFile, "closed.m4a")
      XCTAssertEqual(restored.segments.map(\.text), ["kept"])
      XCTAssertTrue(restored.complete)
    }
  }

  func testMeetingDeletedBeforeTheLinkLosesItsClosedAudioFile() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let id = journal.begin(FileTranscript(source: "Deleted", duration: 0))
      let audio = try HistoryAudioFile(
        kind: .meeting, directory: HistoryAudioFile.directory(in: folder))
      audio.write([Float](repeating: 0.2, count: 16_000), at: 0)
      try journal.delete(id)

      audio.close(linking: { name in try journal.linkAudio(name, to: id) })
      audio.finalizeBeforeExit()
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: HistoryAudioFile.directory(in: folder).appendingPathComponent(audio.name).path))
      XCTAssertFalse(HistoryAudioFile.active.contains(audio.name))
    }
  }

  private func lockedDatabase(_ folder: URL) throws -> SQLiteLockHolder {
    _ = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    return try SQLiteLockHolder(database: folder.appendingPathComponent("recordings.sqlite3"))
  }

  func testRecordCreationIsRetriedWithTheSameIdWhenTheDatabaseIsBusy() throws {
    try withFolder { folder in
      let holder = try lockedDatabase(folder)
      defer { holder.release() }
      let journal = MeetingJournal(directory: folder, createAttempts: 3, retryDelay: 0.1)
      var document = FileTranscript(source: "Retried", duration: 0)
      document.audioFileInProgress = "pending.m4a"
      let id = journal.begin(document)
      DispatchQueue.global().asyncAfter(deadline: .now() + 5.5) { holder.release() }
      journal.flush()

      let saved = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(saved.audioFileInProgress, "pending.m4a")
      XCTAssertEqual(
        try journal.saved(retentionDays: RecordingRetention.days, now: Date()).count, 1)
    }
  }

  func testFileOfARecordThatWasNeverCreatedIsKeptWhenItsLinkFindsNoRecord() throws {
    try withFolder { folder in
      let holder = try lockedDatabase(folder)
      defer { holder.release() }
      let journal = MeetingJournal(directory: folder, createAttempts: 1, retryDelay: 0.1)
      let id = journal.begin(FileTranscript(source: "Never created", duration: 0))
      let audio = try HistoryAudioFile(
        kind: .meeting, directory: HistoryAudioFile.directory(in: folder))
      audio.write([Float](repeating: 0.2, count: 16_000), at: 0)
      journal.flush()
      holder.release()
      audio.close(linking: { name in try journal.linkAudio(name, to: id) })
      audio.finalizeBeforeExit()

      XCTAssertNil(try journal.read(id))
      XCTAssertTrue(
        HistoryAudioFile.isDecodable(
          HistoryAudioFile.directory(in: folder).appendingPathComponent(audio.name)))
    }
  }

  func testClosingBeforeTheQueuedRowExistsStillLinksTheAudio() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let gate = DispatchSemaphore(value: 0)
      MeetingJournal.writer.async { gate.wait() }
      let id = journal.begin(FileTranscript(source: "Quit at once", duration: 0))
      let audio = try HistoryAudioFile(
        kind: .meeting, directory: HistoryAudioFile.directory(in: folder))
      audio.write([Float](repeating: 0.2, count: 16_000), at: 0)
      audio.close(linking: { name in try journal.linkAudio(name, to: id) })
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { gate.signal() }
      audio.finalizeBeforeExit()

      XCTAssertEqual(try journal.read(id)?.audioFile, audio.name)
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: HistoryAudioFile.directory(in: folder).appendingPathComponent(audio.name).path))
    }
  }

  @MainActor
  func testStoppingDoesNotWaitForADatabaseThatIsLocked() throws {
    try withFolder { folder in
      let journal = MeetingJournal(directory: folder)
      let workflow = MeetingWorkflow(modes: ModeCoordinator(), journal: journal)
      var transcript: FileTranscript? = workflow.makeTranscript(title: "Busy", startedAt: Date())
      _ = workflow.beginAutosave(try XCTUnwrap(transcript), enabled: true, onError: { _ in })
      journal.flush()
      let holder = try SQLiteLockHolder(
        database: folder.appendingPathComponent("recordings.sqlite3"))
      defer { holder.release() }
      workflow.append(
        [TranscriptSegment(start: 0, end: 1, text: "queued")], until: 1, elapsed: 1,
        to: &transcript)

      let began = Date()
      workflow.finalize(&transcript, elapsed: 2, reason: .requested)
      workflow.release()
      XCTAssertLessThan(Date().timeIntervalSince(began), 1)
      holder.release()
      journal.flush()
    }
  }

  func testEditingRecordLeavesExpirationUnchanged() throws {
    try withFolder { folder in
      var document = FileTranscript(source: "Старая встреча", duration: 1)
      document.startedAt = Date().addingTimeInterval(-31 * 86400)
      let journal = MeetingJournal(directory: folder)
      let id = try journal.save(document)
      document.segments = [TranscriptSegment(start: 0, end: 1, text: "Правка")]
      try journal.save(document, to: id)
      XCTAssertEqual(try journal.read(id)?.segments.first?.text, "Правка")
      XCTAssertTrue(try journal.saved(retentionDays: RecordingRetention.days, now: Date()).isEmpty)
      XCTAssertNil(try journal.read(id))
    }
  }

  @MainActor
  func testAutosaveTogglePreservesOneRecordWithFullTextAndOneAudioFile() throws {
    try withFolder { folder in
      let audioDirectory = HistoryAudioFile.directory(in: folder)
      try FileManager.default.createDirectory(
        at: audioDirectory, withIntermediateDirectories: true)
      let audioName = "\(UUID().uuidString).caf"
      let audioURL = audioDirectory.appendingPathComponent(audioName)
      try Data([1, 2, 3]).write(to: audioURL)
      let journal = MeetingJournal(directory: folder)
      let workflow = MeetingWorkflow(modes: ModeCoordinator(), journal: journal)
      var document = workflow.makeTranscript(title: "Toggle", startedAt: Date())
      document.audioFile = audioName
      var transcript: FileTranscript? = document
      let id = try XCTUnwrap(workflow.beginAutosave(document, enabled: true, onError: { _ in }))
      workflow.append(
        [TranscriptSegment(start: 0, end: 1, text: "before")], until: 1, elapsed: 1,
        to: &transcript)
      _ = workflow.setAutosave(
        false, state: .recording, elapsed: 2, transcript: transcript, onError: { _ in })
      workflow.append(
        [TranscriptSegment(start: 1, end: 2, text: "while off")], until: 2, elapsed: 2,
        to: &transcript)
      let resumed = workflow.setAutosave(
        true, state: .recording, elapsed: 2, transcript: transcript, onError: { _ in })
      workflow.append(
        [TranscriptSegment(start: 2, end: 3, text: "after")], until: 3, elapsed: 3,
        to: &transcript)
      workflow.finalize(&transcript, elapsed: 3, reason: .requested)

      XCTAssertEqual(resumed, id)
      let records = try journal.saved(retentionDays: RecordingRetention.days, now: Date())
      XCTAssertEqual(records.map(\.id), [id])
      XCTAssertEqual(
        records.first?.transcript.segments.map(\.text), ["before", "while off", "after"])
      XCTAssertEqual(records.first?.transcript.audioFile, audioName)
      XCTAssertEqual(records.first?.transcript.complete, true)

      try journal.delete(id)
      XCTAssertTrue(try journal.saved(retentionDays: RecordingRetention.days, now: Date()).isEmpty)
      XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }
  }
}
