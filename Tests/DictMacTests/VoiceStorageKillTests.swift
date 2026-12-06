import DictCore
import Foundation
import XCTest

@testable import DictLocalAI
@testable import DictStorage

private struct FileKeyProvider: VoiceKeyProvider {
  let url: URL

  func lookup(keyID: String) -> VoiceKeyLookup {
    guard let data = try? Data(contentsOf: url) else { return .absent }
    return .found(data)
  }

  func create(keyID: String) throws -> Data {
    guard !FileManager.default.fileExists(atPath: url.path) else {
      throw VoiceKeyError.alreadyExists
    }
    let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    try key.write(to: url)
    return key
  }

  func delete(keyID: String) throws { try? FileManager.default.removeItem(at: url) }
}

private struct PausingKeyProvider: VoiceKeyProvider {
  let inner: FileKeyProvider
  let progress: FileHandle

  func lookup(keyID: String) -> VoiceKeyLookup { inner.lookup(keyID: keyID) }

  func create(keyID: String) throws -> Data {
    try? progress.write(contentsOf: Data("1\n".utf8))
    while true { Thread.sleep(forTimeInterval: 1) }
  }

  func delete(keyID: String) throws { try inner.delete(keyID: keyID) }
}

final class VoiceStorageKillTests: IsolatedTestCase {
  private let marker = "DICT_FAULT_PURGE"
  private static let model = EmbeddingModelRecord(
    modelID: "kill-model", family: "test", revision: "r1",
    weightsSHA256: String(repeating: "b", count: 64), dimension: 4, frontendHash: "fh",
    runtime: "test")
  private static let consent = ConsentStatement(
    statementVersion: "1", locale: "en", subject: .otherAttested, scope: "recognize on this Mac")

  private struct Stores {
    let history: RecordingStore
    let coordinator: VoiceDataCoordinator
  }

  private func stores(
    _ folder: URL, journal: PeopleJournalMode, busyTimeoutMillis: Int = 5_000,
    keyProvider: (any VoiceKeyProvider)? = nil
  ) throws -> Stores {
    let history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let coordinator = VoiceDataCoordinator(
      directory: PeopleDirectory.url(dataDirectory: folder), history: history,
      keyProvider: keyProvider ?? FileKeyProvider(url: folder.appendingPathComponent("voice.key")),
      sealer: AESGCMVoiceSampleSealer(), journalMode: journal,
      busyTimeoutMillis: busyTimeoutMillis)
    return Stores(history: history, coordinator: coordinator)
  }

  private func ids(_ folder: URL) throws -> [String: UUID] {
    let text = try String(contentsOf: folder.appendingPathComponent("ids.txt"))
    var result: [String: UUID] = [:]
    for line in text.split(separator: "\n") {
      let parts = line.split(separator: "=")
      result[String(parts[0])] = UUID(uuidString: String(parts[1]))
    }
    return result
  }

  func testChildPurgesUntilKilled() throws {
    let value = ProcessInfo.processInfo.environment[marker]
    try XCTSkipUnless(value != nil, "Child entry point: runs only when \(marker) is set")
    let parts = try XCTUnwrap(value).split(separator: "|").map(String.init)
    let folder = URL(fileURLWithPath: parts[5], isDirectory: true)
    let journal: PeopleJournalMode = parts[0] == "wal" ? .wal : .delete
    let scope = parts[1]
    let point = parts[2]
    let position = Int(parts[3]) ?? 0
    let phase = parts[4]
    let progress = try FileHandle(forWritingTo: folder.appendingPathComponent("progress.txt"))
    @Sendable func stop() -> Never {
      try? progress.write(contentsOf: Data("1\n".utf8))
      while true { Thread.sleep(forTimeInterval: 1) }
    }
    let s = try stores(folder, journal: journal)
    let known = try ids(folder)
    let anna = try XCTUnwrap(known["anna"])
    switch point {
    case "step":
      let target: PurgeScope = [
        "person": .person, "all": .all, "samples": .samples, "merge": .merge,
      ][
        scope]!
      s.coordinator.faultInjection = { now, step, at in
        if now == target, step == position, (phase == "before") == (at == .before) { stop() }
      }
    case "history":
      let count = Counter()
      s.history.beforeCommit = { if count.next() == position { stop() } }
    default:
      let people = try s.coordinator.people()
      let count = Counter()
      people.beforeCommit = { if count.next() == position { stop() } }
    }
    switch scope {
    case "person": try s.coordinator.deletePerson(anna, removeNames: false)
    case "all": try s.coordinator.deleteAllVoiceData(removeNames: false)
    case "samples": try s.coordinator.revokeSample(try XCTUnwrap(known["sample"]))
    default: _ = try s.coordinator.mergePeople(source: try XCTUnwrap(known["bob"]), into: anna)
    }
    XCTFail("The child finished without reaching its stop point: \(value ?? "")")
  }

  func testChildResumesPurges() throws {
    let value = ProcessInfo.processInfo.environment["DICT_FAULT_RESUME"]
    try XCTSkipUnless(value != nil, "Child entry point: runs only when DICT_FAULT_RESUME is set")
    let parts = try XCTUnwrap(value).split(separator: "|").map(String.init)
    let folder = URL(fileURLWithPath: parts[1], isDirectory: true)
    let s = try stores(folder, journal: parts[0] == "wal" ? .wal : .delete)
    let outcome = try s.coordinator.resumePendingPurges()
    try "resumed=\(outcome.resumed) deferred=\(outcome.deferred)".write(
      to: folder.appendingPathComponent("resume.txt"), atomically: true, encoding: .utf8)
  }

  func testChildTriesToWrite() throws {
    let value = ProcessInfo.processInfo.environment["DICT_FAULT_WRITER"]
    try XCTSkipUnless(value != nil, "Child entry point: runs only when DICT_FAULT_WRITER is set")
    let parts = try XCTUnwrap(value).split(separator: "|").map(String.init)
    let folder = URL(fileURLWithPath: parts[0], isDirectory: true)
    let s = try stores(folder, journal: .wal, busyTimeoutMillis: 200)
    var outcome = "ok"
    do {
      let people = try s.coordinator.people()
      if parts[1] == "create" {
        _ = try people.createPerson(name: "Late")
      } else {
        let target = try XCTUnwrap(try ids(folder)[String(parts[1].dropFirst("sample:".count))])
        _ = try people.addSample(
          person: target, modelID: Self.model.modelID, vector: [0.1, 0.2, 0.3, 0.4],
          netSpeechSeconds: 9, source: .microphone, consent: Self.consent)
      }
    } catch { outcome = "\(error)" }
    try outcome.write(
      to: folder.appendingPathComponent("writer.txt"), atomically: true, encoding: .utf8)
  }

  func testChildAddsASampleAndPausesBeforeTheKey() throws {
    let value = ProcessInfo.processInfo.environment["DICT_FAULT_KEYPAUSE"]
    try XCTSkipUnless(value != nil, "Child entry point: runs only when DICT_FAULT_KEYPAUSE is set")
    let folder = URL(fileURLWithPath: try XCTUnwrap(value), isDirectory: true)
    let progress = try FileHandle(forWritingTo: folder.appendingPathComponent("progress.txt"))
    let provider = PausingKeyProvider(
      inner: FileKeyProvider(url: folder.appendingPathComponent("voice.key")), progress: progress)
    let s = try stores(folder, journal: .wal, keyProvider: provider)
    let anna = try XCTUnwrap(try ids(folder)["anna"])
    _ = try s.coordinator.people().addSample(
      person: anna, modelID: Self.model.modelID, vector: [0.1, 0.2, 0.3, 0.4],
      netSpeechSeconds: 9, source: .microphone, consent: Self.consent)
    XCTFail("The child did not stop before the key")
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
      lock.withLock {
        value += 1
        return value
      }
    }
  }

  private func prepare(_ journal: PeopleJournalMode, withSample: Bool = true) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-purge-kill-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    FileManager.default.createFile(
      atPath: folder.appendingPathComponent("progress.txt").path, contents: nil)
    let s = try stores(folder, journal: journal)
    let people = try s.coordinator.people()
    try people.registerModel(Self.model)
    let anna = try people.createPerson(name: "Anna")
    let bob = try people.createPerson(name: "Bob")
    let sample =
      try withSample
      ? people.addSample(
        person: anna.id, modelID: Self.model.modelID, vector: [0.1, 0.2, 0.3, 0.4],
        netSpeechSeconds: 9, source: .microphone, consent: Self.consent
      ).id : UUID()
    var document = FileTranscript(source: "Meeting", duration: 4)
    document.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Hello", speakerID: "1"),
      TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
    ]
    let recording = try s.history.create(document, category: .meeting)
    let layout = try XCTUnwrap(try s.history.layoutHash(for: recording))
    try s.coordinator.assignManual(
      recording: recording, slot: "1", person: anna.id, layoutHash: layout)
    try s.coordinator.assignManual(
      recording: recording, slot: "2", person: bob.id, layoutHash: layout)
    let second = try s.history.create(document, category: .meeting)
    let run = try s.history.beginMatchingRun(
      recording: second, slot: "1", modelID: Self.model.modelID)
    try s.coordinator.commitAutoResult(
      run, person: anna.id, expectedGeneration: anna.generation, modelID: Self.model.modelID,
      mode: .suggested)
    let text = "anna=\(anna.id)\nbob=\(bob.id)\nsample=\(sample)\nrecording=\(recording)\n"
    try text.write(to: folder.appendingPathComponent("ids.txt"), atomically: true, encoding: .utf8)
    s.coordinator.closePeople()
    return folder
  }

  private func progress(_ folder: URL) -> Int {
    let text = (try? String(contentsOf: folder.appendingPathComponent("progress.txt"))) ?? ""
    return text.split(separator: "\n").count
  }

  private func runToExit(filter: String, key: String, value: String, in folder: URL) throws -> Int32
  {
    let child = try ChildTest.process(filter: filter)
    var environment = ProcessInfo.processInfo.environment
    environment[key] = value
    environment["DICT_LOG_DIR"] = folder.appendingPathComponent("logs").path
    child.environment = environment
    try child.run()
    XCTAssertTrue(ChildTest.wait(child, timeout: 60), "The child did not exit")
    return child.terminationStatus
  }

  private func spawnUntilReady(
    _ folder: URL, filter: String, key: String, value: String
  ) throws -> Process {
    FileManager.default.createFile(
      atPath: folder.appendingPathComponent("progress.txt").path, contents: nil)
    let child = try ChildTest.process(filter: filter)
    var environment = ProcessInfo.processInfo.environment
    environment[key] = value
    environment["DICT_LOG_DIR"] = folder.appendingPathComponent("logs").path
    child.environment = environment
    try child.run()
    let deadline = Date().addingTimeInterval(60)
    while progress(folder) < 1, child.isRunning, Date() < deadline {
      Thread.sleep(forTimeInterval: 0.02)
    }
    guard child.isRunning, progress(folder) >= 1 else {
      if child.isRunning { kill(child.processIdentifier, SIGKILL) }
      XCTFail("The child did not reach its stop point (\(key)=\(value))")
      throw CocoaError(.userCancelled)
    }
    return child
  }

  private func sigkill(_ child: Process) {
    kill(child.processIdentifier, SIGKILL)
    XCTAssertTrue(ChildTest.wait(child, timeout: 30))
    XCTAssertEqual(child.terminationReason, .uncaughtSignal)
    XCTAssertEqual(child.terminationStatus, SIGKILL)
  }

  private func startAndKill(
    _ folder: URL, journal: PeopleJournalMode, scope: String, point: String, position: Int,
    phase: String = "before", whileStopped hold: () throws -> Void = {}
  ) throws {
    let mode = journal == .wal ? "wal" : "delete"
    let child = try spawnUntilReady(
      folder, filter: "VoiceStorageKillTests/testChildPurgesUntilKilled", key: marker,
      value: [mode, scope, point, String(position), phase, folder.path].joined(separator: "|"))
    defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
    try hold()
    sigkill(child)
  }

  private func killAt(
    journal: PeopleJournalMode, scope: String, point: String, position: Int,
    phase: String = "before", expectedStep: Int?, withSample: Bool = true
  ) throws -> (folder: URL, stores: Stores, started: Bool) {
    let folder = try prepare(journal, withSample: withSample)
    try startAndKill(
      folder, journal: journal, scope: scope, point: point, position: position, phase: phase)
    let s = try stores(folder, journal: journal)
    let rows = try s.history.unfinishedPurges()
    XCTAssertEqual(
      rows.first?.step, expectedStep, "\(journal) \(scope) \(point) \(position) \(phase)")
    return (folder, s, !rows.isEmpty)
  }

  private func assertFinishes(
    _ result: (folder: URL, stores: Stores, started: Bool), scope: String,
    journal: PeopleJournalMode,
    _ label: String
  ) throws {
    let known = try ids(result.folder)
    let anna = try XCTUnwrap(known["anna"])
    let recording = try XCTUnwrap(known["recording"])
    let s = result.stores
    if !result.started {
      XCTAssertEqual(try s.history.assignmentRows(person: anna), 2, "untouched: \(label)")
      XCTAssertNotNil(try s.coordinator.people().person(id: anna), "untouched: \(label)")
      return
    }
    s.coordinator.closePeople()
    let mode = journal == .wal ? "wal" : "delete"
    let status = try runToExit(
      filter: "VoiceStorageKillTests/testChildResumesPurges", key: "DICT_FAULT_RESUME",
      value: "\(mode)|\(result.folder.path)", in: result.folder)
    XCTAssertEqual(status, 0, "The resuming process failed: \(label)")
    XCTAssertEqual(
      try String(contentsOf: result.folder.appendingPathComponent("resume.txt")),
      "resumed=1 deferred=false", label)
    let fresh = try stores(result.folder, journal: journal)
    let history = fresh.history
    XCTAssertTrue(try history.unfinishedPurges().isEmpty, "journal closed: \(label)")
    let names = try XCTUnwrap(try history.load(recording)).speakerNames
    switch scope {
    case "all":
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: PeopleDirectory.url(dataDirectory: result.folder).path), "folder: \(label)")
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: result.folder.appendingPathComponent("voice.key").path), "key: \(label)")
      XCTAssertEqual(try history.assignmentRows(), 0, label)
      XCTAssertEqual(names, ["1": "Anna", "2": "Bob"], "names kept: \(label)")
    case "samples":
      let people = try fresh.coordinator.people()
      XCTAssertTrue(try people.samples(of: anna).isEmpty, label)
      XCTAssertNotNil(try people.person(id: anna), label)
      let rows = try history.assignments(for: recording).filter { $0.personID == anna }
      XCTAssertEqual(rows.map(\.kind), [.manualAssign], "manual link kept: \(label)")
      XCTAssertEqual(
        try history.assignmentRows(person: anna), 1, "the revoked person has no auto row: \(label)")
    case "merge":
      let bob = try XCTUnwrap(known["bob"])
      XCTAssertNil(try fresh.coordinator.people().person(id: bob), label)
      XCTAssertEqual(try history.assignmentRows(person: bob), 0, label)
      XCTAssertEqual(try history.assignmentRows(person: anna), 3, label)
    default:
      XCTAssertNil(try fresh.coordinator.people().person(id: anna), "person: \(label)")
      XCTAssertEqual(try history.assignmentRows(person: anna), 0, "links: \(label)")
      XCTAssertEqual(names["1"], "Anna", "the name moved to the recording: \(label)")
    }
  }

  func testPersonDeletionFinishesAfterSIGKILLAtEveryStep() throws {
    for journal in [PeopleJournalMode.wal, .delete] {
      for step in 2...5 {
        for phase in ["before", "after"] {
          let label = "\(journal) person step \(step) \(phase)"
          let result = try killAt(
            journal: journal, scope: "person", point: "step", position: step, phase: phase,
            expectedStep: step - 1)
          XCTAssertTrue(result.started, label)
          try assertFinishes(result, scope: "person", journal: journal, label)
        }
      }
    }
  }

  func testOtherPurgesFinishAfterSIGKILLAtEveryStepInBothJournalModes() throws {
    let steps: [(String, [Int])] = [("all", [2, 3, 4]), ("samples", [2, 3]), ("merge", [2, 3])]
    for journal in [PeopleJournalMode.wal, .delete] {
      for (scope, list) in steps {
        for step in list {
          for phase in ["before", "after"] {
            let label = "\(journal) \(scope) step \(step) \(phase)"
            let result = try killAt(
              journal: journal, scope: scope, point: "step", position: step, phase: phase,
              expectedStep: step - 1)
            XCTAssertTrue(result.started, label)
            try assertFinishes(result, scope: scope, journal: journal, label)
          }
        }
      }
    }
  }

  private static let transactionHooks:
    [(scope: String, point: String, position: Int, expectedStep: Int?)] = [
      ("person", "history", 1, nil), ("person", "history", 2, 2), ("person", "history", 3, 2),
      ("person", "people", 1, 1), ("person", "people", 2, 3),
      ("samples", "history", 1, nil), ("samples", "history", 2, 2), ("samples", "people", 1, 1),
      ("merge", "history", 1, nil), ("merge", "history", 2, 1), ("merge", "people", 1, 2),
      ("all", "history", 1, nil), ("all", "history", 2, 1), ("all", "history", 3, 1),
    ]

  func testEveryPurgeFinishesAfterSIGKILLInsideATransaction() throws {
    for journal in [PeopleJournalMode.wal, .delete] {
      for hook in Self.transactionHooks {
        let label = "\(journal) \(hook.scope) \(hook.point) commit \(hook.position)"
        let result = try killAt(
          journal: journal, scope: hook.scope, point: hook.point, position: hook.position,
          expectedStep: hook.expectedStep)
        XCTAssertEqual(result.started, hook.expectedStep != nil, label)
        try assertFinishes(result, scope: hook.scope, journal: journal, label)
      }
    }
  }

  func testAHookThatTheChildNeverReachesFailsTheTest() throws {
    let folder = try prepare(.wal)
    var failed = false
    XCTExpectFailure("The child finishes without stopping") {
      do {
        try startAndKill(
          folder, journal: .wal, scope: "person", point: "history", position: 99)
      } catch { failed = true }
    }
    XCTAssertTrue(failed)
  }

  func testAPurgeWaitsForAWriterThatPausedBeforeTheKeyAndLeavesNoKey() throws {
    let folder = try prepare(.wal, withSample: false)
    let key = folder.appendingPathComponent("voice.key")
    let child = try spawnUntilReady(
      folder, filter: "VoiceStorageKillTests/testChildAddsASampleAndPausesBeforeTheKey",
      key: "DICT_FAULT_KEYPAUSE", value: folder.path)
    defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
    let s = try stores(folder, journal: .wal)
    XCTAssertThrowsError(try s.coordinator.deleteAllVoiceData(removeNames: false)) {
      XCTAssertEqual(
        $0 as? VoiceDataError, .anotherProcessIsPurging,
        "The purge must not pass a writer that is about to create the key")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: key.path))
    sigkill(child)
    try stores(folder, journal: .wal).coordinator.deleteAllVoiceData(removeNames: false)
    XCTAssertFalse(FileManager.default.fileExists(atPath: key.path), "No key after the purge")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: PeopleDirectory.url(dataDirectory: folder).path))
  }

  func testNoSampleReachesAProfileOfAnUnfinishedMergeAfterSIGKILL() throws {
    let result = try killAt(
      journal: .wal, scope: "merge", point: "step", position: 2, expectedStep: 1)
    XCTAssertTrue(result.started)
    let folder = result.folder
    for name in ["bob", "anna"] {
      _ = try runToExit(
        filter: "VoiceStorageKillTests/testChildTriesToWrite", key: "DICT_FAULT_WRITER",
        value: "\(folder.path)|sample:\(name)", in: folder)
      XCTAssertEqual(
        try String(contentsOf: folder.appendingPathComponent("writer.txt")),
        "personPurgePending", "sample for \(name)")
    }
    try assertFinishes(result, scope: "merge", journal: .wal, "after the refused writers")
  }

  func testNoOtherProcessWritesToPeopleWhileDeleteAllIsStoppedBeforeTheKeyDeletion() throws {
    let folder = try prepare(.wal)
    let people = PeopleDirectory.url(dataDirectory: folder)
    try startAndKill(
      folder, journal: .wal, scope: "all", point: "step", position: 4, phase: "before",
      whileStopped: {
        XCTAssertFalse(FileManager.default.fileExists(atPath: people.path), "Control: folder gone")
        let status = try runToExit(
          filter: "VoiceStorageKillTests/testChildTriesToWrite", key: "DICT_FAULT_WRITER",
          value: "\(folder.path)|create", in: folder)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(
          try String(contentsOf: folder.appendingPathComponent("writer.txt")), "busy",
          "A writer must wait for the purge that holds the lock")
        XCTAssertFalse(FileManager.default.fileExists(atPath: people.path), "No folder was made")
      })
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: folder.appendingPathComponent("voice.key").path))
    _ = try runToExit(
      filter: "VoiceStorageKillTests/testChildTriesToWrite", key: "DICT_FAULT_WRITER",
      value: "\(folder.path)|create", in: folder)
    XCTAssertEqual(
      try String(contentsOf: folder.appendingPathComponent("writer.txt")), "deleteAllPending")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: people.path), "The refused open made no folder")
    try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
    try Data([1]).write(to: people.appendingPathComponent("late.bin"))
    let status = try runToExit(
      filter: "VoiceStorageKillTests/testChildResumesPurges", key: "DICT_FAULT_RESUME",
      value: "wal|\(folder.path)", in: folder)
    XCTAssertEqual(status, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: people.path))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: folder.appendingPathComponent("voice.key").path))
  }
}
