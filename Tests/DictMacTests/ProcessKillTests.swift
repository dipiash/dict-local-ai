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
    XCTAssertEqual(spec.count, 2)
    let folder = URL(fileURLWithPath: try XCTUnwrap(spec.dropFirst().first), isDirectory: true)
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
    func size() -> Int {
      for directory in [folder, HistoryAudioFile.directory(in: folder)] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard let name = files.first(where: { $0.hasSuffix(".m4a") }) else { continue }
        let attributes = try? FileManager.default.attributesOfItem(
          atPath: directory.appendingPathComponent(name).path)
        return (attributes?[.size] as? Int) ?? 0
      }
      return 0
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
      } else if last > 0, Date().timeIntervalSince(since) >= quiet {
        return
      }
    }
    XCTFail("The audio file kept changing for \(Int(limit)) s")
  }

  private func runChildAndKill(
    mode: String, folder: URL, signal: Int32, minimum: Int = 5, feedSeconds: Int? = nil,
    settle: Bool = false
  ) throws -> Int {
    let child = try ChildTest.process(filter: "ProcessKillTests/testChildWritesUntilKilled")
    var environment = ProcessInfo.processInfo.environment
    environment[marker] = "\(mode):\(folder.path)"
    if let feedSeconds { environment["DICT_FAULT_FEED_SECONDS"] = String(feedSeconds) }
    environment["DICT_DATA_DIR"] = folder.appendingPathComponent("test-data").path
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
