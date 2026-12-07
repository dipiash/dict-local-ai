import DictApplication
import DictCore
import DictStorage
import XCTest

final class StorageFaultTests: IsolatedTestCase {
  private let sqliteBusy: Int32 = 5
  private let sqliteFull: Int32 = 13

  private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
  }

  private func transcript(_ text: String, segments: Int = 1) -> FileTranscript {
    var document = FileTranscript(source: "Fault", duration: Double(segments))
    document.segments = (0..<segments).map {
      TranscriptSegment(start: Double($0), end: Double($0 + 1), text: text)
    }
    document.complete = true
    return document
  }

  private func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-fault-\(UUID().uuidString)", isDirectory: true)
  }

  private func primaryCode(_ error: Error) throws -> Int32 {
    let storage = try XCTUnwrap(error as? RecordingStorageError, "Not a storage error: \(error)")
    return try XCTUnwrap(storage.code, "The storage error has no SQLite code") & 0xff
  }

  private func failureCode(_ body: () throws -> some Any) throws -> Int32 {
    do {
      _ = try body()
    } catch {
      return try primaryCode(error)
    }
    XCTFail("Expected the write to fail")
    return 0
  }

  func testNoSpaceFailsTheWriteKeepsStoredRecordsAndRecovers() throws {
    try TinyVolume.with { volume in
      let database = volume.mount.appendingPathComponent("recordings.sqlite3")
      let events = Events()
      let store = try RecordingStore(url: database) { event, details in
        events.add("\(event) \(details)")
      }
      let kept = try store.create(transcript("kept words"), category: .dictation)
      try volume.fill()
      XCTAssertLessThan(try XCTUnwrap(volume.freeBytes), 4096)

      let big = transcript(String(repeating: "x", count: 2_000), segments: 200)
      XCTAssertEqual(
        try failureCode { try store.create(big, category: .dictation) }, sqliteFull)
      XCTAssertTrue(
        events.all.contains { $0.hasPrefix("create_failed") && $0.contains("sqlite_code=") })

      XCTAssertEqual(try store.list(category: .dictation).map(\.id), [kept])
      XCTAssertEqual(try store.load(kept)?.segments.first?.text, "kept words")

      try volume.freeFiller()
      let later = try store.create(transcript("later words"), category: .dictation)
      XCTAssertEqual(Set(try store.list(category: .dictation).map(\.id)), [kept, later])
      XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
    }
  }

  func testNoSpaceDuringAppendKeepsSegmentsAlreadyStored() throws {
    try TinyVolume.with { volume in
      let database = volume.mount.appendingPathComponent("recordings.sqlite3")
      let store = try RecordingStore(url: database)
      let id = try store.create(transcript("first", segments: 2), category: .meeting)
      try volume.fill()
      XCTAssertLessThan(try XCTUnwrap(volume.freeBytes), 4096)

      let big = (0..<200).map {
        TranscriptSegment(
          start: Double($0), end: Double($0 + 1), text: String(repeating: "y", count: 2_000))
      }
      XCTAssertEqual(
        try failureCode { try store.append(id, segments: big, until: 200) }, sqliteFull)
      XCTAssertEqual(try store.load(id)?.segments.map(\.text), ["first", "first"])

      try volume.freeFiller()
      XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
      XCTAssertEqual(try store.load(id)?.segments.count, 2)
    }
  }

  func testCorruptDatabaseFailsToOpenAndTheFileIsLeftAsItWas() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let database = folder.appendingPathComponent("recordings.sqlite3")
    let garbage = Data((0..<8_192).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    try garbage.write(to: database)
    let events = Events()

    XCTAssertThrowsError(
      try RecordingStore(url: database) { event, details in events.add("\(event) \(details)") })
    XCTAssertTrue(events.all.contains { $0.hasPrefix("open_failed") })
    XCTAssertEqual(try Data(contentsOf: database), garbage)
  }

  func testReadOnlyVolumeFailsToOpenForWritingAndKeepsRecords() throws {
    try TinyVolume.with { volume in
      let database = volume.mount.appendingPathComponent("recordings.sqlite3")
      let id: UUID
      do {
        let store = try RecordingStore(url: database)
        id = try store.create(transcript("kept words"), category: .dictation)
      }
      let before = try SQLiteShell.query(database, "SELECT count(*) FROM recordings")
      try volume.remount(readOnly: true)
      let bytes = try Data(contentsOf: database)

      do {
        _ = try RecordingStore(url: database)
        XCTFail("Opening for writing on a read-only volume must fail")
      } catch {
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(underlying?.domain, NSPOSIXErrorDomain, "\(error)")
        XCTAssertEqual(underlying?.code, Int(EROFS), "\(error)")
      }
      XCTAssertEqual(try Data(contentsOf: database), bytes)

      try volume.remount(readOnly: false)
      let reopened = try RecordingStore(url: database)
      XCTAssertEqual(try reopened.load(id)?.segments.first?.text, "kept words")
      XCTAssertEqual(try reopened.list(category: .dictation).count, Int(before))
      _ = try reopened.create(transcript("after"), category: .dictation)
      XCTAssertEqual(try reopened.list(category: .dictation).count, Int(before)! + 1)
    }
  }

  func testLockedDatabaseFailsWithBusyWithoutPartialRecordAndRecovers() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = folder.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let kept = try store.create(transcript("kept words"), category: .dictation)

    let holder = try SQLiteLockHolder(database: database)
    defer { holder.release() }
    XCTAssertEqual(
      try failureCode { try store.create(transcript("blocked"), category: .dictation) },
      sqliteBusy)
    XCTAssertEqual(try store.list(category: .dictation).map(\.id), [kept])

    holder.release()
    let later = try store.create(transcript("later words"), category: .dictation)
    XCTAssertEqual(Set(try store.list(category: .dictation).map(\.id)), [kept, later])
    XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
  }

  func testReadingStaysResponsiveWhileTheAudioLinkWaitsForALockedDatabase() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let database = folder.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let id = try store.create(transcript("kept words"), category: .meeting)
    let holder = try SQLiteLockHolder(database: database)
    defer { holder.release() }

    let linking = Thread { try? store.setAudioReference(id: id, name: "a.m4a") }
    linking.start()
    Thread.sleep(forTimeInterval: 0.5)
    let began = Date()
    XCTAssertEqual(try store.load(id)?.segments.first?.text, "kept words")
    XCTAssertEqual(try store.list(category: .meeting).count, 1)
    XCTAssertLessThan(Date().timeIntervalSince(began), 1)
    holder.release()
  }

  func testSavingAnOldDraftKeepsTheAudioLinkWrittenAfterItWasOpened() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let id = try store.create(transcript("original"), category: .meeting)
    let draft = try XCTUnwrap(store.load(id))
    XCTAssertNil(draft.audioFile)

    try store.setAudioReference(id: id, name: "late.m4a")
    var edited = draft
    edited.segments = [TranscriptSegment(start: 0, end: 1, text: "edited")]
    try store.replace(id, transcript: edited)

    XCTAssertEqual(try store.load(id)?.audioFile, "late.m4a")
    XCTAssertEqual(try store.load(id)?.segments.map(\.text), ["edited"])
  }
}
