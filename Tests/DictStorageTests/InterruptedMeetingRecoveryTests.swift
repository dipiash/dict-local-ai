import DictCore
import DictStorage
import Foundation
import XCTest

final class InterruptedMeetingRecoveryTests: XCTestCase {
  private func withStore(_ body: (RecordingStore) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("recordings.sqlite3")
    try body(try RecordingStore(url: url))
  }

  private func meeting(
    _ text: String, complete: Bool = false, audio: String? = nil
  ) -> FileTranscript {
    var document = FileTranscript(source: "Meeting", duration: 4)
    document.segments = [TranscriptSegment(start: 0, end: 4, text: text, speakerID: "1")]
    document.processedUntil = 4
    document.complete = complete
    document.audioFile = audio
    return document
  }

  func testUnfinishedMeetingIsMarkedOnceAndItsSavedTextStays() throws {
    try withStore { store in
      let id = try store.create(meeting("saved before the crash"), category: .meeting)
      let before = try XCTUnwrap(store.load(id))
      XCTAssertNil(before.interrupted)

      XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [id])
      let after = try XCTUnwrap(store.load(id))
      XCTAssertEqual(after.interrupted, true)
      XCTAssertFalse(after.complete)
      XCTAssertEqual(after.segments, before.segments)
      XCTAssertEqual(after.processedUntil, 4)

      XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [])
      XCTAssertEqual(try store.load(id), after)
      XCTAssertEqual(try store.list(category: .meeting).count, 1)
    }
  }

  func testFinishedAndOtherRecordsAreLeftAlone() throws {
    try withStore { store in
      let done = try store.create(meeting("done", complete: true), category: .meeting)
      let dictation = try store.create(
        meeting("dictated", complete: true), category: .dictation)
      let stopped = try store.create(meeting("stopped by an error"), category: .meeting)
      try store.finish(stopped, duration: 5, complete: false)

      XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [])
      XCTAssertNil(try store.load(done)?.interrupted)
      XCTAssertNil(try store.load(dictation)?.interrupted)
      XCTAssertEqual(try store.load(stopped)?.interrupted, true)
    }
  }

  func testUnfinishedDictationIsMarkedInterruptedLikeAMeeting() throws {
    try withStore { store in
      let id = try store.create(meeting("dictated"), category: .dictation)
      XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [id])
      let after = try XCTUnwrap(store.load(id))
      XCTAssertEqual(after.interrupted, true)
      XCTAssertFalse(after.complete)
      XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [])
    }
  }

  func testCompletingAMeetingClearsTheMarker() throws {
    try withStore { store in
      let id = try store.create(meeting("text"), category: .meeting)
      try store.finish(id, duration: 4, complete: false)
      XCTAssertEqual(try store.load(id)?.interrupted, true)
      try store.finish(id, duration: 4, complete: true)
      XCTAssertNil(try store.load(id)?.interrupted)
    }
  }

  func testLinkToAnAudioFileThatCannotBePlayedIsDropped() throws {
    try withStore { store in
      let broken = try store.create(meeting("a", audio: "broken.m4a"), category: .meeting)
      let fine = try store.create(meeting("b", audio: "fine.m4a"), category: .meeting)

      XCTAssertEqual(
        Set(try store.recoverInterruptedMeetings { $0 == "fine.m4a" }), [broken, fine])
      XCTAssertNil(try store.load(broken)?.audioFile)
      XCTAssertEqual(try store.load(fine)?.audioFile, "fine.m4a")
      XCTAssertEqual(try store.load(broken)?.segments.map(\.text), ["a"])
    }
  }

  func testSpeakerNameSuggestionsThatTheCrashSkippedAreRestored() throws {
    try withStore { store in
      let id = try store.create(meeting("Меня зовут Анна Примерова"), category: .meeting)
      XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [id])
      XCTAssertEqual(try store.load(id)?.speakerNameSuggestions["1"], "Анна Примерова")
    }
  }

  func testRecordsSavedBeforeTheMarkerExistedStillDecode() throws {
    let legacy = """
      {"source":"Old","duration":1,"processedUntil":1,"complete":false,"speakerNames":{},\
      "speakerNameSuggestions":{},"timestampBasis":"seconds_from_session_start",\
      "timestampPrecision":"approximate_asr_frames_and_speaker_turns","segments":[]}
      """
    let decoded = try JSONDecoder().decode(FileTranscript.self, from: Data(legacy.utf8))
    XCTAssertNil(decoded.interrupted)
  }

  private func pending(_ name: String, complete: Bool = true) -> FileTranscript {
    var document = meeting("pending", complete: complete)
    document.audioFileInProgress = name
    return document
  }

  func testPendingNameOfAnyCategoryBecomesTheLinkWhenTheFileDecodes() throws {
    try withStore { store in
      let dictation = try store.create(pending("d.m4a"), category: .dictation)
      let file = try store.create(pending("f.m4a"), category: .file)
      let broken = try store.create(pending("broken.m4a"), category: .file)
      let checked = ["d.m4a": true, "f.m4a": true, "broken.m4a": false]

      XCTAssertEqual(try store.recoverInterruptedMeetings(checked: checked), [])
      XCTAssertEqual(try store.load(dictation)?.audioFile, "d.m4a")
      XCTAssertEqual(try store.load(file)?.audioFile, "f.m4a")
      XCTAssertNil(try store.load(broken)?.audioFile)
      for id in [dictation, file, broken] {
        XCTAssertNil(try store.load(id)?.audioFileInProgress)
      }
      let again = try store.load(dictation)
      XCTAssertEqual(try store.recoverInterruptedMeetings(checked: checked), [])
      XCTAssertEqual(try store.load(dictation), again)
    }
  }

  func testPendingNameStaysWhenAWriterStillRunsOrTheFileWasNotChecked() throws {
    try withStore { store in
      let running = try store.create(pending("running.m4a"), category: .dictation)
      let unchecked = try store.create(pending("new.m4a"), category: .dictation)

      _ = try store.recoverInterruptedMeetings(
        checked: ["running.m4a": true], active: ["running.m4a"])
      XCTAssertNil(try store.load(running)?.audioFile)
      XCTAssertEqual(try store.load(running)?.audioFileInProgress, "running.m4a")
      XCTAssertNil(try store.load(unchecked)?.audioFile)
      XCTAssertEqual(try store.load(unchecked)?.audioFileInProgress, "new.m4a")
    }
  }

  func testDeletingARecordAlsoDeletesItsPendingFileUnlessAWriterRunsOnIt() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let audio = folder.appendingPathComponent("Audio")
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio,
      activeAudio: { ["live.m4a"] })
    for name in ["gone.m4a", "live.m4a"] {
      try Data([1]).write(to: audio.appendingPathComponent(name))
    }
    let gone = try store.create(pending("gone.m4a"), category: .dictation)
    let live = try store.create(pending("live.m4a"), category: .dictation)

    try store.delete(gone)
    try store.delete(live)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: audio.appendingPathComponent("gone.m4a").path))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: audio.appendingPathComponent("live.m4a").path))
  }

  func testOnlyTheMeetingsChosenBeforeTheCheckAreMarked() throws {
    try withStore { store in
      let crashed = try store.create(meeting("crashed"), category: .meeting)
      let finishing = try store.create(meeting("finishing"), category: .meeting)
      let candidates = try store.recoveryCandidates()
      let started = try store.create(meeting("started just now"), category: .meeting)
      try store.finish(finishing, duration: 4, complete: true)

      XCTAssertEqual(
        try store.recoverInterruptedMeetings(checked: [:], candidates: candidates), [crashed])
      XCTAssertEqual(try store.load(crashed)?.interrupted, true)
      XCTAssertNil(try store.load(started)?.interrupted)
      XCTAssertNil(try store.load(finishing)?.interrupted)
    }
  }

  private func twoFiles(_ system: String, _ own: String) -> FileTranscript {
    var document = meeting("two tracks")
    document.audioFileInProgress = system
    document.ownVoiceAudioFileInProgress = own
    return document
  }

  func testCrashedMeetingLinksBothFilesThatDecode() throws {
    try withStore { store in
      let id = try store.create(twoFiles("s.m4a", "m.m4a"), category: .meeting)
      XCTAssertEqual(
        try store.recoverInterruptedMeetings { _ in true }, [id])
      let loaded = try XCTUnwrap(store.load(id))
      XCTAssertEqual(loaded.audioFile, "s.m4a")
      XCTAssertEqual(loaded.ownVoiceAudioFile, "m.m4a")
      XCTAssertNil(loaded.audioFileInProgress)
      XCTAssertNil(loaded.ownVoiceAudioFileInProgress)
    }
  }

  func testUnreadableMicrophoneFileGetsNoLinkAndTheSystemFileStays() throws {
    try withStore { store in
      let id = try store.create(twoFiles("s.m4a", "m.m4a"), category: .meeting)
      _ = try store.recoverInterruptedMeetings { $0 == "s.m4a" }
      let loaded = try XCTUnwrap(store.load(id))
      XCTAssertEqual(loaded.audioFile, "s.m4a")
      XCTAssertNil(loaded.ownVoiceAudioFile)
      XCTAssertNil(loaded.ownVoiceAudioFileInProgress)
    }
  }

  func testMicrophoneNameStaysPendingWhileItsWriterRuns() throws {
    try withStore { store in
      let id = try store.create(twoFiles("s.m4a", "m.m4a"), category: .meeting)
      _ = try store.recoverInterruptedMeetings(
        checked: ["s.m4a": true, "m.m4a": true], active: ["m.m4a"])
      let loaded = try XCTUnwrap(store.load(id))
      XCTAssertNil(loaded.ownVoiceAudioFile)
      XCTAssertEqual(loaded.ownVoiceAudioFileInProgress, "m.m4a")
    }
  }

  func testDeletingACrashedMeetingDeletesTheMicrophoneFileToo() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let audio = folder.appendingPathComponent("Audio")
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio)
    for name in ["s.m4a", "m.m4a"] {
      try Data([1]).write(to: audio.appendingPathComponent(name))
    }
    let id = try store.create(twoFiles("s.m4a", "m.m4a"), category: .meeting)
    try store.delete(id)
    for name in ["s.m4a", "m.m4a"] {
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: audio.appendingPathComponent(name).path))
    }
  }

  func testLinkingTheMicrophoneFileClearsItsPendingName() throws {
    try withStore { store in
      let id = try store.create(twoFiles("s.m4a", "m.m4a"), category: .meeting)
      try store.setOwnVoiceAudioReference(id: id, name: "m.m4a")
      let loaded = try XCTUnwrap(store.load(id))
      XCTAssertEqual(loaded.ownVoiceAudioFile, "m.m4a")
      XCTAssertNil(loaded.ownVoiceAudioFileInProgress)
      XCTAssertEqual(loaded.audioFileInProgress, "s.m4a")
    }
  }
}
