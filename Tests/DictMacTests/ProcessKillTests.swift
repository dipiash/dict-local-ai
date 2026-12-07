import AVFoundation
import CSQLite
import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

@testable import DictLocalAI

final class ProcessKillTests: IsolatedTestCase {
  private let marker = "DICT_FAULT_CHILD"

  func testChildWritesUntilKilled() throws {
    let value = ProcessInfo.processInfo.environment[marker]
    try XCTSkipUnless(value != nil, "Child entry point: runs only when \(marker) is set")
    let spec = try XCTUnwrap(value).split(separator: ":", maxSplits: 1).map(String.init)
    let folder = URL(fileURLWithPath: spec[1], isDirectory: true)
    let progress = folder.appendingPathComponent("progress.txt")
    FileManager.default.createFile(atPath: progress.path, contents: nil)
    let log = try FileHandle(forWritingTo: progress)
    func report(_ count: Int) { try? log.write(contentsOf: Data("\(count)\n".utf8)) }
    let database = folder.appendingPathComponent("recordings.sqlite3")

    switch spec[0] {
    case "store":
      let store = try RecordingStore(url: database)
      for index in 1...2_000 {
        var document = FileTranscript(source: "Kill \(index)", duration: 1)
        document.segments = [TranscriptSegment(start: 0, end: 1, text: "word \(index)")]
        document.complete = true
        _ = try store.create(document, category: .dictation)
        report(index)
      }
    case "journal":
      let journal = MeetingJournal(directory: folder)
      journal.begin(FileTranscript(source: "Kill meeting", duration: 0))
      for index in 1...2_000 {
        journal.append(
          [TranscriptSegment(start: Double(index), end: Double(index) + 1, text: "line \(index)")],
          until: Double(index) + 1)
        journal.flush()
        report(index)
      }
    case "meeting":
      let journal = MeetingJournal(directory: folder)
      let audio = try HistoryAudioFile(
        kind: .meeting, directory: HistoryAudioFile.directory(in: folder))
      var document = FileTranscript(source: "Kill meeting", duration: 0)
      document.audioFileInProgress = audio.name
      journal.begin(document)
      var generator = SystemRandomNumberGenerator()
      for index in 1...2_000 {
        let samples = (0..<16_000).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        audio.write(samples, at: Double(index - 1))
        journal.append(
          [TranscriptSegment(start: Double(index), end: Double(index) + 1, text: "line \(index)")],
          until: Double(index) + 1)
        journal.flush()
        audio.waitForWrites()
        report(index)
        Thread.sleep(forTimeInterval: 0.02)
      }
    case "dictation":
      let journal = MeetingJournal(directory: folder, category: .dictation)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil, historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      var document = FileTranscript(source: "Kill dictation", duration: 0)
      document.audioFileInProgress = recording.pendingName
      journal.begin(document)
      var generator = SystemRandomNumberGenerator()
      for index in 1...2_000 {
        recording.write((0..<16_000).map { _ in Float.random(in: -0.5...0.5, using: &generator) })
        journal.append(
          [TranscriptSegment(start: Double(index), end: Double(index) + 1, text: "word \(index)")],
          until: Double(index) + 1)
        journal.flush()
        recording.waitForWrites()
        report(index)
        Thread.sleep(forTimeInterval: 0.02)
      }
    case "dictation-early":
      let tenths = ProcessInfo.processInfo.environment["DICT_FAULT_FEED_TENTHS"].flatMap(Int.init)
      let journal = MeetingJournal(directory: folder, category: .dictation)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil, historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      var document = FileTranscript(source: "Kill dictation", duration: 0)
      document.audioFileInProgress = recording.pendingName
      journal.begin(document)
      journal.flush()
      var generator = SystemRandomNumberGenerator()
      for index in 1...(tenths ?? 1) {
        recording.write((0..<1_600).map { _ in Float.random(in: -0.5...0.5, using: &generator) })
        recording.waitForWrites()
        report(index)
        Thread.sleep(forTimeInterval: 0.01)
      }
      Thread.sleep(forTimeInterval: 600)
    case "audio":
      let audio = try HistoryAudioFile(kind: .meeting, directory: folder)
      var generator = SystemRandomNumberGenerator()
      let limit = ProcessInfo.processInfo.environment["DICT_FAULT_FEED_SECONDS"].flatMap(Int.init)
      for index in 1...(limit ?? 2_000) {
        let samples = (0..<16_000).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
        audio.write(samples, at: Double(index - 1))
        report(Int(audio.acceptedFrames / 16_000))
        Thread.sleep(forTimeInterval: limit == nil ? 0.1 : 0.01)
      }
      Thread.sleep(forTimeInterval: 600)
    case "transaction":
      let store = try RecordingStore(url: database)
      for index in 1...3 {
        _ = try store.create(
          FileTranscript(source: "Committed \(index)", duration: 1), category: .dictation)
      }
      var handle: OpaquePointer?
      XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
      func run(_ sql: String) {
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
      }
      run("PRAGMA busy_timeout=5000")
      run("BEGIN IMMEDIATE")
      run(
        """
        INSERT INTO recordings (id,category,title,created_at,updated_at,meta)
        VALUES ('UNCOMMITTED','dictation','Never committed',0,0,x'7b7d')
        """)
      run(
        """
        INSERT INTO recording_segments (recording_id,seq,start,end,text)
        VALUES ('UNCOMMITTED',0,0,1,'never committed')
        """)
      var rows: Int32 = 0
      var statement: OpaquePointer?
      sqlite3_prepare_v2(handle, "SELECT count(*) FROM recordings", -1, &statement, nil)
      if sqlite3_step(statement) == SQLITE_ROW { rows = sqlite3_column_int(statement, 0) }
      sqlite3_finalize(statement)
      if rows == 4 { report(1) }
      Thread.sleep(forTimeInterval: 120)
    default:
      XCTFail("Unknown child mode \(spec[0])")
    }
  }

  private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-fault-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private func progressCount(_ folder: URL) -> Int {
    let text = (try? String(contentsOf: folder.appendingPathComponent("progress.txt"))) ?? ""
    return text.split(separator: "\n").compactMap { Int($0) }.max() ?? 0
  }

  private func waitUntilTheAudioFileStopsGrowing(
    in folder: URL, quiet: TimeInterval = 1.5, limit: TimeInterval = 60
  ) {
    func size() -> Int? {
      for directory in [folder, HistoryAudioFile.directory(in: folder)] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard let name = files.first(where: { $0.hasSuffix(".m4a") }) else { continue }
        let attributes = try? FileManager.default.attributesOfItem(
          atPath: directory.appendingPathComponent(name).path)
        return attributes?[.size] as? Int
      }
      return nil
    }
    let deadline = Date().addingTimeInterval(limit)
    var last = size()
    var since = Date()
    while Date() < deadline {
      Thread.sleep(forTimeInterval: 0.1)
      let now = size()
      if now != last {
        last = now
        since = Date()
      } else if last != nil, Date().timeIntervalSince(since) >= quiet {
        return
      }
    }
    XCTFail("The audio file did not appear or settle within \(Int(limit)) s")
  }

  private func runChildAndKill(
    mode: String, folder: URL, signal: Int32, minimum: Int = 5, feedSeconds: Int? = nil,
    feedTenths: Int? = nil, settle: Bool = false
  ) throws -> Int {
    let child = try ChildTest.process(filter: "ProcessKillTests/testChildWritesUntilKilled")
    var environment = ProcessInfo.processInfo.environment
    environment[marker] = "\(mode):\(folder.path)"
    if let feedSeconds { environment["DICT_FAULT_FEED_SECONDS"] = String(feedSeconds) }
    if let feedTenths { environment["DICT_FAULT_FEED_TENTHS"] = String(feedTenths) }
    environment["DICT_LOG_DIR"] = folder.appendingPathComponent("logs").path
    child.environment = environment
    try child.run()
    defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }

    let deadline = Date().addingTimeInterval(60)
    while progressCount(folder) < minimum, child.isRunning, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.02)
    }
    XCTAssertTrue(child.isRunning, "The child ended before it was killed")
    XCTAssertGreaterThanOrEqual(
      progressCount(folder), minimum, "The child did not report \(minimum) in 60 s")
    if settle { waitUntilTheAudioFileStopsGrowing(in: folder) }
    kill(child.processIdentifier, signal)
    XCTAssertTrue(ChildTest.wait(child, timeout: 30), "The child did not exit after the signal")
    XCTAssertEqual(child.terminationReason, .uncaughtSignal)
    XCTAssertEqual(child.terminationStatus, signal)
    return progressCount(folder)
  }

  func testKilledWhileSavingRecordsKeepsEveryCommittedRecord() throws {
    for signal in [SIGKILL, SIGTERM] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let reported = try runChildAndKill(mode: "store", folder: folder, signal: signal)

      let database = folder.appendingPathComponent("recordings.sqlite3")
      XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
      let store = try RecordingStore(url: database)
      let stored = try store.list(category: .dictation).count
      XCTAssertGreaterThanOrEqual(stored, reported, "signal \(signal)")
      XCTAssertLessThanOrEqual(stored, reported + 1, "signal \(signal)")
      XCTAssertEqual(
        try SQLiteShell.query(
          database,
          "SELECT count(*) FROM recordings r WHERE NOT EXISTS "
            + "(SELECT 1 FROM recording_segments s WHERE s.recording_id = r.id)"), "0",
        "signal \(signal)")
      _ = try store.create(FileTranscript(source: "After", duration: 1), category: .dictation)
    }
  }

  func testKilledInsideAnOpenTransactionRollsTheUnfinishedWriteBack() throws {
    for signal in [SIGKILL, SIGTERM] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      _ = try runChildAndKill(mode: "transaction", folder: folder, signal: signal, minimum: 1)

      let database = folder.appendingPathComponent("recordings.sqlite3")
      XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
      XCTAssertEqual(
        try SQLiteShell.query(database, "SELECT count(*) FROM recordings"), "3", "signal \(signal)")
      XCTAssertEqual(
        try SQLiteShell.query(
          database, "SELECT count(*) FROM recording_segments WHERE recording_id='UNCOMMITTED'"),
        "0", "signal \(signal)")
      let store = try RecordingStore(url: database)
      _ = try store.create(FileTranscript(source: "After", duration: 1), category: .dictation)
      XCTAssertEqual(try store.list(category: .dictation).count, 4)
    }
  }

  func testKilledMidMeetingKeepsTheSegmentsAlreadySaved() throws {
    for signal in [SIGKILL, SIGTERM] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let reported = try runChildAndKill(mode: "journal", folder: folder, signal: signal)

      let database = folder.appendingPathComponent("recordings.sqlite3")
      XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
      let meetings = try MeetingJournal(directory: folder)
        .saved(retentionDays: RecordingRetention.days, now: Date())
      XCTAssertEqual(meetings.count, 1, "signal \(signal)")
      let meeting = try XCTUnwrap(meetings.first?.transcript)
      XCTAssertFalse(meeting.complete, "signal \(signal)")
      XCTAssertGreaterThanOrEqual(meeting.segments.count, reported, "signal \(signal)")
      XCTAssertEqual(meeting.segments.first?.text, "line 1")
    }
  }

  func testKilledMidMeetingShowsAsInterruptedAfterRestartWithoutDuplicates() throws {
    for signal in [SIGKILL, SIGTERM] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let reported = try runChildAndKill(
        mode: "meeting", folder: folder, signal: signal, minimum: 20)
      let database = folder.appendingPathComponent("recordings.sqlite3")

      let journal = MeetingJournal(directory: folder)
      journal.recoverInterrupted()
      journal.flush()
      let afterFirst = try SQLiteShell.query(database, "SELECT hex(meta) FROM recordings")
      journal.recoverInterrupted()
      journal.flush()

      XCTAssertEqual(try SQLiteShell.query(database, "PRAGMA integrity_check"), "ok")
      XCTAssertEqual(
        try SQLiteShell.query(database, "SELECT count(*) FROM recordings"), "1", "signal \(signal)")
      XCTAssertEqual(
        try SQLiteShell.query(database, "SELECT hex(meta) FROM recordings"), afterFirst,
        "signal \(signal)")
      let meeting = try XCTUnwrap(
        journal.saved(retentionDays: RecordingRetention.days, now: Date()).first?.transcript)
      XCTAssertEqual(meeting.interrupted, true, "signal \(signal)")
      XCTAssertFalse(meeting.complete, "signal \(signal)")
      XCTAssertGreaterThanOrEqual(meeting.segments.count, reported, "signal \(signal)")
      XCTAssertEqual(meeting.segments.first?.text, "line 1")
      XCTAssertEqual(meeting.processedUntil, meeting.segments.last?.end)
      let name = try XCTUnwrap(meeting.audioFile, "signal \(signal)")
      XCTAssertNil(meeting.audioFileInProgress, "signal \(signal)")
      let seconds = try readableSeconds(
        HistoryAudioFile.directory(in: folder).appendingPathComponent(name))
      XCTAssertGreaterThanOrEqual(
        seconds, Double(reported) - Self.fragmentSeconds - 1, "signal \(signal)")
    }
  }

  func testKilledMidDictationShowsAsInterruptedWithItsTextAndAudioAfterRestart() throws {
    for signal in [SIGKILL, SIGTERM] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let reported = try runChildAndKill(
        mode: "dictation", folder: folder, signal: signal, minimum: 20)
      let database = folder.appendingPathComponent("recordings.sqlite3")

      let journal = MeetingJournal(directory: folder, category: .dictation)
      journal.recoverInterrupted()
      journal.flush()
      journal.recoverInterrupted()
      journal.flush()

      XCTAssertEqual(
        try SQLiteShell.query(database, "SELECT count(*) FROM recordings"), "1", "signal \(signal)")
      let id = try XCTUnwrap(
        UUID(uuidString: try SQLiteShell.query(database, "SELECT id FROM recordings")))
      let dictation = try XCTUnwrap(journal.read(id), "signal \(signal)")
      XCTAssertEqual(dictation.interrupted, true, "signal \(signal)")
      XCTAssertFalse(dictation.complete, "signal \(signal)")
      XCTAssertGreaterThanOrEqual(dictation.segments.count, reported, "signal \(signal)")
      XCTAssertEqual(dictation.segments.first?.text, "word 1")
      let name = try XCTUnwrap(dictation.audioFile, "signal \(signal)")
      XCTAssertNil(dictation.audioFileInProgress, "signal \(signal)")
      let seconds = try readableSeconds(
        HistoryAudioFile.directory(in: folder).appendingPathComponent(name))
      XCTAssertGreaterThanOrEqual(
        seconds, Double(reported) - Self.fragmentSeconds - 1, "signal \(signal)")
    }
  }

  func testKilledDictationKeepsItsFirstSecondAndNeverLinksAnUnreadableFile() throws {
    for (signal, tenths) in [(SIGKILL, 5), (SIGKILL, 15), (SIGTERM, 15)] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      _ = try runChildAndKill(
        mode: "dictation-early", folder: folder, signal: signal, minimum: tenths,
        feedTenths: tenths, settle: true)
      let journal = MeetingJournal(directory: folder, category: .dictation)
      journal.recoverInterrupted()
      journal.flush()
      let database = folder.appendingPathComponent("recordings.sqlite3")
      let id = try XCTUnwrap(
        UUID(uuidString: try SQLiteShell.query(database, "SELECT id FROM recordings")))
      let dictation = try XCTUnwrap(journal.read(id), "signal \(signal) tenths \(tenths)")
      XCTAssertEqual(dictation.interrupted, true)
      XCTAssertNil(dictation.audioFileInProgress, "tenths \(tenths)")
      if tenths >= 10 {
        let name = try XCTUnwrap(dictation.audioFile, "signal \(signal) tenths \(tenths)")
        let seconds = try readableSeconds(
          HistoryAudioFile.directory(in: folder).appendingPathComponent(name))
        XCTAssertGreaterThanOrEqual(
          seconds, 0.9, "No readable fragment within a second, signal \(signal)")
      } else if let name = dictation.audioFile {
        _ = try readableSeconds(HistoryAudioFile.directory(in: folder).appendingPathComponent(name))
      }
    }
  }

  func testKilledMeetingWhoseAudioCannotBeReadGetsNoLink() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let audioFolder = HistoryAudioFile.directory(in: folder)
    try FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true)
    for (name, bytes) in [("cut.m4a", Data(repeating: 7, count: 100)), ("missing.m4a", nil)] {
      let journal = MeetingJournal(directory: folder)
      var document = FileTranscript(source: name, duration: 0)
      document.audioFileInProgress = name
      let id = journal.begin(document)
      if let bytes { try bytes.write(to: audioFolder.appendingPathComponent(name)) }
      journal.flush()
      journal.recoverInterrupted()
      journal.flush()

      let meeting = try XCTUnwrap(journal.read(id), name)
      XCTAssertEqual(meeting.interrupted, true, name)
      XCTAssertNil(meeting.audioFile, name)
      XCTAssertNil(meeting.audioFileInProgress, name)
    }
  }

  func testFinishedMeetingKeepsItsLinkWhenTheInProgressNameIsStale() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let journal = MeetingJournal(directory: folder)
    var document = FileTranscript(source: "Done", duration: 0)
    document.audioFileInProgress = "open.m4a"
    let id = journal.begin(document)
    try journal.linkAudio("closed.m4a", to: id)
    journal.finish(duration: 1, complete: true)
    journal.flush()

    let meeting = try XCTUnwrap(journal.read(id))
    XCTAssertEqual(meeting.audioFile, "closed.m4a")
    XCTAssertNil(meeting.audioFileInProgress)
  }

  private func finishedMeetingWithOpenName(
    _ folder: URL, name: String, link: String? = nil
  ) throws -> (MeetingJournal, UUID) {
    let journal = MeetingJournal(directory: folder)
    var document = FileTranscript(source: "Finished", duration: 0)
    document.audioFileInProgress = name
    let id = journal.begin(document)
    if let link { try journal.linkAudio(link, to: id) }
    journal.finish(duration: 3, complete: true)
    journal.flush()
    return (journal, id)
  }

  private func writeClosedAudio(in folder: URL, seconds: Int) throws -> String {
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: HistoryAudioFile.directory(in: folder))
    audio.write([Float](repeating: 0.2, count: 16_000 * seconds), at: 0)
    XCTAssertTrue(audio.finalizeSynchronously())
    return audio.name
  }

  func testFinishedMeetingWithoutLinkGetsItsReadableAudioAtRecovery() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let name = try writeClosedAudio(in: folder, seconds: 2)
    let (journal, id) = try finishedMeetingWithOpenName(folder, name: name)
    XCTAssertNil(try journal.read(id)?.audioFile)

    for _ in 0..<2 {
      journal.recoverInterrupted()
      journal.flush()
      let meeting = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(meeting.audioFile, name)
      XCTAssertNil(meeting.audioFileInProgress)
      XCTAssertTrue(meeting.complete)
      XCTAssertNil(meeting.interrupted)
    }
  }

  func testRecoveryNeverReplacesAWorkingLinkWithTheInProgressName() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let linked = try writeClosedAudio(in: folder, seconds: 2)
    let other = try writeClosedAudio(in: folder, seconds: 3)
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"),
      audioDirectory: HistoryAudioFile.directory(in: folder))
    var document = FileTranscript(source: "Both", duration: 3)
    document.complete = true
    document.audioFile = linked
    document.audioFileInProgress = other
    let id = try store.create(document, category: .meeting)

    let journal = MeetingJournal(directory: folder)
    journal.recoverInterrupted()
    journal.flush()
    let meeting = try XCTUnwrap(journal.read(id))
    XCTAssertEqual(meeting.audioFile, linked)
    XCTAssertNil(meeting.audioFileInProgress)
  }

  func testAudioThatOpensButDoesNotDecodeGetsNoLink() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let audioFolder = HistoryAudioFile.directory(in: folder)
    let audio = try HistoryAudioFile(kind: .meeting, directory: audioFolder)
    var generator = SystemRandomNumberGenerator()
    audio.write(
      (0..<(16_000 * 30)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }, at: 0)
    XCTAssertTrue(audio.finalizeSynchronously())
    let url = audioFolder.appendingPathComponent(audio.name)
    try damage(url, from: 4, to: 5)
    XCTAssertNoThrow(try AVAudioFile(forReading: url))
    XCTAssertFalse(HistoryAudioFile.isDecodable(url))

    let (journal, id) = try finishedMeetingWithOpenName(folder, name: audio.name)
    journal.recoverInterrupted()
    journal.flush()
    let meeting = try XCTUnwrap(journal.read(id))
    XCTAssertNil(meeting.audioFile)
    XCTAssertNil(meeting.audioFileInProgress)
  }

  func testAudioWithADamagedMiddleDoesNotDecodeAndGetsNoLink() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let audioFolder = HistoryAudioFile.directory(in: folder)
    let audio = try HistoryAudioFile(kind: .meeting, directory: audioFolder)
    var generator = SystemRandomNumberGenerator()
    audio.write(
      (0..<(16_000 * 30)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }, at: 0)
    XCTAssertTrue(audio.finalizeSynchronously())
    let url = audioFolder.appendingPathComponent(audio.name)
    XCTAssertTrue(HistoryAudioFile.isDecodable(url))
    try damage(url, from: 2, to: 3)
    XCTAssertNoThrow(try AVAudioFile(forReading: url))
    XCTAssertFalse(HistoryAudioFile.isDecodable(url))

    let (journal, id) = try finishedMeetingWithOpenName(folder, name: audio.name)
    journal.recoverInterrupted()
    journal.flush()
    XCTAssertNil(try journal.read(id)?.audioFile)
  }

  private func damage(_ url: URL, from first: Int, to last: Int) throws {
    var data = try Data(contentsOf: url)
    var offset = 0
    var start = 0
    var length = 0
    while offset + 8 <= data.count {
      var size = data[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
      var header = 8
      if size == 1, offset + 16 <= data.count {
        size = data[(offset + 8)..<(offset + 16)].reduce(0) { $0 << 8 | Int($1) }
        header = 16
      } else if size == 0 {
        size = data.count - offset
      }
      guard size >= header else { break }
      if String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self) == "mdat" {
        start = offset + header
        length = size - header
      }
      offset += size
    }
    XCTAssertGreaterThan(length, 0)
    var state: UInt64 = 5
    for index in (start + length * first / 5)..<(start + length * last / 5) {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      data[index] = UInt8(truncatingIfNeeded: state >> 33)
    }
    try data.write(to: url)
  }

  func testKilledBeforeTheFirstFragmentGetsALinkOnlyIfTheFileDecodes() throws {
    for signal in [SIGKILL, SIGTERM] {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let reported = try runChildAndKill(
        mode: "meeting", folder: folder, signal: signal, minimum: 1)
      XCTAssertLessThan(Double(reported), Self.fragmentSeconds, "The kill came after one fragment")
      let audioFolder = HistoryAudioFile.directory(in: folder)
      let files = try FileManager.default.contentsOfDirectory(atPath: audioFolder.path)
        .filter { $0.hasSuffix(".m4a") }
      let name = try XCTUnwrap(files.first)
      let decodes = HistoryAudioFile.isDecodable(audioFolder.appendingPathComponent(name))

      let journal = MeetingJournal(directory: folder)
      journal.recoverInterrupted()
      journal.flush()
      let meeting = try XCTUnwrap(
        journal.saved(retentionDays: RecordingRetention.days, now: Date()).first?.transcript)
      XCTAssertEqual(meeting.audioFile, decodes ? name : nil, "signal \(signal)")
      XCTAssertEqual(meeting.interrupted, true, "signal \(signal)")
    }
  }

  private static let fragmentSeconds = AssetWriterAudioOutput.fragmentSeconds

  private func readableSeconds(_ url: URL) throws -> Double {
    let file = try AVAudioFile(forReading: url)
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(
        pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(file.length, 1))))
    try file.read(into: buffer)
    XCTAssertEqual(Int64(buffer.frameLength), file.length)
    return Double(buffer.frameLength) / file.processingFormat.sampleRate
  }

  func testKilledAfterAKnownNumberOfAcceptedSecondsLosesAtMostOneFragment() throws {
    let cases: [(Int32, Int)] = [
      (SIGKILL, 6), (SIGKILL, 8), (SIGKILL, 11), (SIGKILL, 13), (SIGKILL, 17),
      (SIGTERM, 6), (SIGTERM, 9), (SIGTERM, 14), (SIGTERM, 18),
    ]
    for (signal, accepted) in cases {
      let folder = try temporaryFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let reported = try runChildAndKill(
        mode: "audio", folder: folder, signal: signal, minimum: accepted, feedSeconds: accepted,
        settle: true)
      XCTAssertEqual(reported, accepted, "The child must accept every second it was fed")
      let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .filter { $0.hasSuffix(".m4a") }
      XCTAssertEqual(files.count, 1, "signal \(signal) at \(accepted)")
      let url = folder.appendingPathComponent(try XCTUnwrap(files.first))

      let seconds = try readableSeconds(url)
      let context = "signal \(signal), accepted \(accepted) s, read \(seconds) s"
      XCTAssertGreaterThan(seconds, 0, context)
      XCTAssertGreaterThanOrEqual(seconds, Double(accepted) - Self.fragmentSeconds, context)
      XCTAssertLessThanOrEqual(seconds, Double(accepted), context)
    }
  }
}
