import CSQLite
import DictApplication
import DictCore
import DictStorage
import Foundation
import Synchronization
import XCTest

final class AudioLinkRaceTests: XCTestCase {
  private var folder: URL!
  private var audio: URL { folder.appendingPathComponent("Audio", isDirectory: true) }

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: folder)
  }

  private func document(_ name: String? = nil) -> FileTranscript {
    var document = FileTranscript(source: "Race", duration: 1)
    document.audioFile = name
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "Text")]
    return document
  }

  func testSavingAnOldDraftCannotBringBackALinkThatCleanupRemoved() throws {
    let name = "old.m4a"
    let file = audio.appendingPathComponent(name)
    FileManager.default.createFile(atPath: file.path, contents: Data([1]))
    let box = Mutex<(RecordingStore, UUID)?>(nil)
    let stale = document(name)
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio,
      removeFile: { url in
        if let (store, id) = box.withLock({ $0 }) {
          try? store.replace(id, transcript: stale)
        }
        return (try? FileManager.default.removeItem(at: url)) != nil
      })
    let id = try store.create(document(name), category: .meeting)
    box.withLock { $0 = (store, id) }

    _ = try store.clearSavedAudio(active: { [] })

    XCTAssertNil(try store.load(id)?.audioFile)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testReplaceNeverWritesTheLinkOrTheMarker() throws {
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio)
    let id = try store.create(document(), category: .meeting)
    try store.setAudioReference(id: id, name: "late.m4a")
    try store.finish(id, duration: 1, complete: false)

    var draft = document("forged.m4a")
    draft.interrupted = nil
    try store.replace(id, transcript: draft)

    let stored = try XCTUnwrap(store.load(id))
    XCTAssertEqual(stored.audioFile, "late.m4a")
    XCTAssertEqual(stored.interrupted, true)
  }

  func testLinkAndDeleteRacingNeverLeaveAFileWithoutAnOwner() throws {
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio)
    for round in 0..<60 {
      let name = "race-\(round).m4a"
      let file = audio.appendingPathComponent(name)
      FileManager.default.createFile(atPath: file.path, contents: Data([1]))
      let id = try store.create(document(), category: .dictation)
      let group = DispatchGroup()
      DispatchQueue.global().async(group: group) {
        try? store.delete(id)
      }
      DispatchQueue.global().async(group: group) {
        do { try store.setAudioReference(id: id, name: name) } catch {
          if (error as? RecordingStorageError)?.kind == .missingRecord {
            try? FileManager.default.removeItem(at: file)
          }
        }
      }
      group.wait()
      XCTAssertNil(try store.load(id))
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "round \(round)")
    }
  }

  func testDraftOpenedBeforeTheFinalJournalCommitIsRejectedAndFinalTextStays() throws {
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio)
    let id = try store.create(document(), category: .meeting)
    let opened = try XCTUnwrap(store.load(id))

    var final = opened
    final.segments = [TranscriptSegment(start: 0, end: 1, text: "final", speakerID: "1")]
    try store.replace(id, transcript: final)
    try store.finish(id, duration: 1, complete: true)

    var edited = opened
    edited.speakerNames["1"] = "Anna"
    XCTAssertThrowsError(try store.replace(id, transcript: edited, expecting: opened)) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .conflict)
    }
    let stored = try XCTUnwrap(store.load(id))
    XCTAssertEqual(stored.segments.map(\.text), ["final"])
    XCTAssertTrue(stored.complete)
    try store.setAudioReference(id: id, name: "a.m4a")
    XCTAssertNoThrow(try store.replace(id, transcript: stored, expecting: stored))
  }

  func testRecoveryContinuesPastARowWhoseMetaCannotBeRead() throws {
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audio)
    let healthy = try store.create(
      document(), category: .meeting, date: Date(timeIntervalSince1970: 1_000))
    let broken = try store.create(
      document(), category: .meeting, date: Date(timeIntervalSince1970: 2_000))
    var database: OpaquePointer?
    let path = folder.appendingPathComponent("recordings.sqlite3").path
    XCTAssertEqual(sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
    defer { sqlite3_close(database) }
    XCTAssertEqual(
      sqlite3_exec(
        database, "UPDATE recordings SET meta=x'7b' WHERE id='\(broken.uuidString)'",
        nil, nil, nil), SQLITE_OK)

    XCTAssertEqual(try store.recoverInterruptedMeetings { _ in true }, [healthy])
    XCTAssertEqual(try store.load(healthy)?.interrupted, true)
  }
}
