import DictApplication
import Foundation
import Synchronization
import XCTest

@testable import DictCore
@testable import DictLocalAI

final class FileQueueTests: IsolatedTestCase {
  private struct Failure: Error {}

  private final class Counter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment() { count.withLock { $0 += 1 } }
  }

  private final class Flag: @unchecked Sendable {
    var value = true
  }

  private final class Store: RecordingWriter {
    private let saved = Mutex<[(UUID, FileTranscript)]>([])
    var created: [FileTranscript] { saved.withLock { $0.map(\.1) } }
    func create(
      _ transcript: FileTranscript, category: RecordingCategory, id: UUID, date: Date
    ) throws -> UUID {
      saved.withLock { $0.append((id, transcript)) }
      return id
    }
    func load(_ id: UUID) -> FileTranscript? { saved.withLock { $0.first { $0.0 == id }?.1 } }
  }

  private final class GateRecognizer: FileRecognizing {
    private struct State {
      var started: [String] = []
      var released: Set<String> = []
      var failing: Set<String> = []
      var ignoresCancel: Set<String> = []
      var inFlight = 0
      var maxInFlight = 0
    }
    private let state = Mutex(State())
    private let richOutput = Mutex(false)
    func returnAuditAndCandidates() { richOutput.withLock { $0 = true } }
    var started: [String] { state.withLock { $0.started } }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    func release(_ name: String) { state.withLock { _ = $0.released.insert(name) } }
    func fail(_ name: String) { state.withLock { _ = $0.failing.insert(name) } }
    func ignoreCancel(_ name: String) { state.withLock { _ = $0.ignoresCancel.insert(name) } }
    func heal(_ name: String) { state.withLock { _ = $0.failing.remove(name) } }

    func transcribeFile(
      _ url: URL, session: RecognitionSession, identifySpeakers: Bool, compareChunks: Bool,
      update: @escaping @MainActor @Sendable (Double, Double, [TranscriptSegment]) -> Void,
      stage: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> FileRecognitionOutput {
      let name = url.lastPathComponent
      state.withLock {
        $0.started.append(name)
        $0.inFlight += 1
        $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
      }
      defer { state.withLock { $0.inFlight -= 1 } }
      let segment = TranscriptSegment(start: 0, end: 5, text: "text of \(name)")
      await update(10, 5, [segment])
      while !state.withLock({ $0.released.contains(name) || $0.failing.contains(name) }),
        !session.cancelled || state.withLock({ $0.ignoresCancel.contains(name) })
      {
        if state.withLock({ $0.ignoresCancel.contains(name) }) {
          try? await Task.sleep(for: .milliseconds(5))
        } else {
          try await Task.sleep(for: .milliseconds(5))
        }
      }
      if session.cancelled { throw CancellationError() }
      if state.withLock({ $0.failing.contains(name) }) { throw Failure() }
      guard richOutput.withLock({ $0 }) else {
        return FileRecognitionOutput(
          segments: [segment], diarizationMethod: "asr-only", audit: nil, asrWarnings: [],
          splitCandidates: [])
      }
      let audit = DiarizationAudit(
        source: name, duration: 10, method: "test", words: [], rawTurns: [],
        pipelineObservations: [
          .init(start: 0, end: 5, stage: "nemotron3_candidate_test", metrics: [:])
        ])
      let split = DiarizationSplitReview.Candidate(
        start: 0, end: 5, transition: 2, beforeSpeaker: "S1", afterSpeaker: "S2",
        supportingWindows: 2)
      return FileRecognitionOutput(
        segments: [segment], diarizationMethod: "asr-only", audit: audit, asrWarnings: [],
        splitCandidates: [split])
    }
  }

  @MainActor
  private func makeSession(
    _ recognizer: GateRecognizer, modes: ModeCoordinator = ModeCoordinator(),
    store: Store? = nil, inspected: Counter = Counter(),
    dictationWait: Duration = .seconds(15), speakerModels: Flag = Flag()
  ) -> FileTranscriptionSession {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let preferences = Preferences(storage: UserDefaultsPreferences(defaults: defaults))
    preferences.saveHistory = store != nil
    preferences.saveAudio = false
    let writer = store ?? Store()
    let session = FileTranscriptionSession(
      recognizer: recognizer,
      workflow: FileTranscriptionWorkflow(modes: modes, writer: { writer }),
      preferences: preferences, historySaved: {}, historySaveFailed: { _ in },
      inspectDuration: { _ in
        inspected.increment()
        return 10
      }, ready: { true }, speakerModelsReady: { speakerModels.value },
      loadRecord: { writer.load($0) }, dictationWait: dictationWait)
    session.identifySpeakers = false
    modes.didChange = { [weak session] in session?.resume() }
    return session
  }

  private nonisolated static func opens(_ gate: DispatchSemaphore) -> Bool {
    gate.wait(timeout: .now() + 5) == .success
  }

  private func urls(_ names: String...) -> [URL] {
    names.map { URL(fileURLWithPath: "/tmp/\($0)") }
  }

  @MainActor
  private func until(
    _ description: String, _ condition: () -> Bool, line: UInt = #line
  ) async {
    for _ in 0..<1000 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out: \(description)", line: line)
  }

  @MainActor
  private func statuses(_ session: FileTranscriptionSession) -> [FileQueueItem.Status] {
    session.items.map(\.status)
  }

  @MainActor
  func testFilesRunOneAtATimeInOrder() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a", "c.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    XCTAssertEqual(statuses(session), [.running, .waiting, .waiting])
    recognizer.release("a.m4a")
    await until("b starts") { recognizer.started == ["a.m4a", "b.m4a"] }
    XCTAssertEqual(statuses(session), [.done, .running, .waiting])
    recognizer.release("b.m4a")
    recognizer.release("c.m4a")
    await until("all done") { self.statuses(session) == [.done, .done, .done] }
    XCTAssertEqual(recognizer.started, ["a.m4a", "b.m4a", "c.m4a"])
    XCTAssertEqual(recognizer.maxInFlight, 1)
    XCTAssertFalse(session.busy)
  }

  @MainActor
  func testFilesAddedWhileRunningJoinTheQueue() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.enqueue(urls("b.m4a"))
    XCTAssertEqual(statuses(session), [.running, .waiting])
    recognizer.release("a.m4a")
    recognizer.release("b.m4a")
    await until("both done") { self.statuses(session) == [.done, .done] }
    XCTAssertEqual(recognizer.started, ["a.m4a", "b.m4a"])
  }

  @MainActor
  func testQueueWaitsWhileDictationOrMeetingIsActive() async {
    for mode in [ModeCoordinator.Mode.dictation, .meeting] {
      let recognizer = GateRecognizer()
      let modes = ModeCoordinator()
      let session = makeSession(recognizer, modes: modes)
      let lease = modes.acquire(mode)
      XCTAssertNotNil(lease)
      session.enqueue(urls("a.m4a", "b.m4a"))
      try? await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(recognizer.started, [], "\(mode)")
      XCTAssertEqual(statuses(session), [.waiting, .waiting])
      XCTAssertFalse(session.running)
      modes.release(lease)
      await until("a starts after \(mode)") { recognizer.started == ["a.m4a"] }
      recognizer.release("a.m4a")
      recognizer.release("b.m4a")
      await until("both done") { self.statuses(session) == [.done, .done] }
    }
  }

  @MainActor
  func testNextFileWaitsWhenDictationStartsBetweenFiles() async {
    let recognizer = GateRecognizer()
    let modes = ModeCoordinator()
    let session = makeSession(recognizer, modes: modes)
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.cancel(session.items[0].id)
    await until("a cancelled and b started") { recognizer.started.count == 2 }
    recognizer.release("b.m4a")
    await until("b done") { self.statuses(session) == [.cancelled, .done] }
    let lease = modes.acquire(.dictation)
    session.enqueue(urls("c.m4a"))
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(recognizer.started, ["a.m4a", "b.m4a"])
    modes.release(lease)
    recognizer.release("c.m4a")
    await until("c done") { self.statuses(session) == [.cancelled, .done, .done] }
  }

  @MainActor
  func testCancelWaitingFileSkipsIt() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a", "c.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.cancel(session.items[1].id)
    XCTAssertEqual(statuses(session), [.running, .cancelled, .waiting])
    recognizer.release("a.m4a")
    recognizer.release("c.m4a")
    await until("done") { self.statuses(session) == [.done, .cancelled, .done] }
    XCTAssertEqual(recognizer.started, ["a.m4a", "c.m4a"])
  }

  @MainActor
  func testCancelCurrentFileContinuesWithNext() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.cancel(session.items[0].id)
    await until("b starts") { recognizer.started == ["a.m4a", "b.m4a"] }
    XCTAssertEqual(statuses(session), [.cancelled, .running])
    XCTAssertEqual(session.items[0].transcript?.segments.count, 1, "partial text is kept")
    recognizer.release("b.m4a")
    await until("b done") { self.statuses(session) == [.cancelled, .done] }
  }

  @MainActor
  func testCancelAllStopsCurrentAndStartsNothing() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a", "c.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.cancelAll()
    await until("idle") { !session.running }
    XCTAssertEqual(statuses(session), [.cancelled, .cancelled, .cancelled])
    XCTAssertEqual(recognizer.started, ["a.m4a"])
    XCTAssertFalse(session.busy)
  }

  @MainActor
  func testFailedFileDoesNotStopQueueAndCanBeRetried() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    recognizer.fail("a.m4a")
    await until("b starts") { recognizer.started == ["a.m4a", "b.m4a"] }
    XCTAssertEqual(statuses(session), [.failed, .running])
    XCTAssertNotNil(session.items[0].detail)
    recognizer.release("b.m4a")
    await until("b done") { self.statuses(session) == [.failed, .done] }

    session.select(session.items[0].id)
    XCTAssertTrue(session.canRetry)
    recognizer.heal("a.m4a")
    session.retryFile()
    await until("a starts again") { recognizer.started == ["a.m4a", "b.m4a", "a.m4a"] }
    XCTAssertEqual(session.items.last?.status, .running)
    recognizer.release("a.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testEachFileKeepsItsOwnResult() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a"))
    recognizer.release("a.m4a")
    recognizer.release("b.m4a")
    await until("both done") { self.statuses(session) == [.done, .done] }
    session.select(session.items[0].id)
    XCTAssertEqual(session.transcript?.segments.map(\.text), ["text of a.m4a"])
    session.select(session.items[1].id)
    XCTAssertEqual(session.transcript?.segments.map(\.text), ["text of b.m4a"])
    XCTAssertTrue(session.unsaved)
  }

  @MainActor
  func testSelectionFollowsQueueUntilUserPicksAnotherFile() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a", "c.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    XCTAssertEqual(session.selectedID, session.items[0].id)
    recognizer.release("a.m4a")
    await until("b starts") { recognizer.started.count == 2 }
    XCTAssertEqual(session.selectedID, session.items[1].id, "follows the running file")
    session.select(session.items[0].id)
    recognizer.release("b.m4a")
    await until("c starts") { recognizer.started.count == 3 }
    XCTAssertEqual(session.selectedID, session.items[0].id, "keeps the user's choice")
    recognizer.release("c.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testEachResultIsSavedToHistoryOnceEvenWhenCancelOverlapsAdd() async {
    let recognizer = GateRecognizer()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.cancel(session.items[0].id)
    session.enqueue(urls("b.m4a"))
    recognizer.release("b.m4a")
    await until("done") { self.statuses(session) == [.cancelled, .done] }
    XCTAssertEqual(store.created.map(\.source).sorted(), ["a.m4a", "b.m4a"])
    XCTAssertFalse(session.unsaved, "saved results do not ask to be saved again")
  }

  @MainActor
  func testASavedFileKeepsItsWordsAndDiarizerTurnsAsFileRecognition() async throws {
    let recognizer = GateRecognizer()
    recognizer.returnAuditAndCandidates()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    session.enqueue(urls("a.m4a"))
    recognizer.release("a.m4a")
    await until("done") { self.statuses(session) == [.done] }
    let saved = try XCTUnwrap(store.created.first)
    let recognition = try XCTUnwrap(saved.recognition)
    XCTAssertEqual(recognition.mode, "file")
    XCTAssertEqual(recognition.segments?.map(\.text), ["text of a.m4a"])
    XCTAssertEqual(recognition.words, [])
    XCTAssertEqual(recognition.diarizerTurns, [])
    XCTAssertEqual(RecognitionReport.saved(saved, id: UUID())?.mode, "file")
  }

  @MainActor
  func testOnlyTheSelectedSavedResultStaysInMemory() async {
    let recognizer = GateRecognizer()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    session.enqueue(urls("a.m4a", "b.m4a"))
    recognizer.release("a.m4a")
    recognizer.release("b.m4a")
    await until("done") { self.statuses(session) == [.done, .done] }
    XCTAssertNil(session.items[0].transcript)
    XCTAssertNotNil(session.items[1].transcript)
    session.select(session.items[0].id)
    XCTAssertEqual(session.transcript?.segments.map(\.text), ["text of a.m4a"])
    XCTAssertNil(session.items[1].transcript)
    XCTAssertNil(session.items[1].audit)
  }

  @MainActor
  func testEditedSavedResultStaysInMemory() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer, store: Store())
    session.identifySpeakers = true
    session.enqueue(urls("a.m4a", "b.m4a"))
    recognizer.release("a.m4a")
    recognizer.release("b.m4a")
    await until("done") { self.statuses(session) == [.done, .done] }
    session.select(session.items[0].id)
    session.assignSpeaker(0, "S1")
    XCTAssertTrue(session.unsaved)
    session.select(session.items[1].id)
    XCTAssertEqual(session.items[0].transcript?.segments.first?.speakerID, "S1")
  }

  @MainActor
  func testRetryGoesBehindWaitingFilesWithCurrentSettings() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer)
    session.enqueue(urls("a.m4a", "b.m4a", "c.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    recognizer.fail("a.m4a")
    await until("b starts") { recognizer.started == ["a.m4a", "b.m4a"] }
    XCTAssertFalse(session.items[0].identifySpeakers)
    recognizer.heal("a.m4a")
    session.select(session.items[0].id)
    session.identifySpeakers = true
    session.retryFile()
    XCTAssertEqual(session.items.map(\.name), ["b.m4a", "c.m4a", "a.m4a"])
    XCTAssertEqual(session.items.last?.identifySpeakers, true)
    recognizer.release("b.m4a")
    recognizer.release("c.m4a")
    recognizer.release("a.m4a")
    await until("done") { !session.busy }
    XCTAssertEqual(recognizer.started, ["a.m4a", "b.m4a", "c.m4a", "a.m4a"])
  }

  @MainActor
  func testCancelBeforeReadingDoesNotOpenTheFile() async {
    let recognizer = GateRecognizer()
    let inspected = Counter()
    let session = makeSession(recognizer, inspected: inspected)
    session.enqueue(urls("a.m4a", "b.m4a"))
    session.cancel(session.items[0].id)
    await until("b starts") { recognizer.started == ["b.m4a"] }
    XCTAssertEqual(inspected.value, 1, "only b was read")
    recognizer.release("b.m4a")
    await until("done") { self.statuses(session) == [.cancelled, .done] }
  }

  @MainActor
  func testQuitStopsTheQueueAndSavesTheCancelledFileBeforeTheGateOpens() async {
    let recognizer = GateRecognizer()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.prepareShutdown()
    XCTAssertEqual(session.items[1].status, .cancelled)
    session.enqueue(urls("c.m4a"))
    XCTAssertEqual(session.items.count, 2, "nothing is added while quitting")
    let gate = session.shutdownGate
    let opened = await withCheckedContinuation { continuation in
      DispatchQueue.global().async { continuation.resume(returning: Self.opens(gate)) }
    }
    XCTAssertTrue(opened)
    XCTAssertEqual(store.created.map(\.source), ["a.m4a"], "the cancelled part is saved")
    XCTAssertEqual(recognizer.started, ["a.m4a"])
    XCTAssertEqual(statuses(session), [.cancelled, .cancelled])
  }

  @MainActor
  func testQuitWithoutRunningFileOpensTheGateAtOnce() {
    let session = makeSession(GateRecognizer())
    session.prepareShutdown()
    XCTAssertEqual(session.shutdownGate.wait(timeout: DispatchTime.now()), .success)
  }

  @MainActor
  func testRefusedDictationHoldsNextFileUntilDictationEnds() async {
    let recognizer = GateRecognizer()
    let modes = ModeCoordinator()
    let session = makeSession(recognizer, modes: modes, dictationWait: .milliseconds(300))
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.dictationWanted()
    recognizer.release("a.m4a")
    await until("a done") { self.session(session, hasStatuses: [.done, .waiting]) }
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(recognizer.started, ["a.m4a"], "the queue holds the next file")
    let lease = modes.acquire(.dictation)
    XCTAssertNotNil(lease)
    session.dictationRecordingStarted()
    try? await Task.sleep(for: .milliseconds(500))
    XCTAssertEqual(
      recognizer.started, ["a.m4a"], "the wait limit does not apply once dictation began")
    modes.release(lease)
    await until("b starts after dictation") { recognizer.started == ["a.m4a", "b.m4a"] }
    recognizer.release("b.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testRefusedDictationWithoutStartingLetsQueueContinueAfterTheLimit() async {
    let recognizer = GateRecognizer()
    let session = makeSession(
      recognizer, dictationWait: .milliseconds(300))
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.dictationWanted()
    recognizer.release("a.m4a")
    await until("a done") { self.session(session, hasStatuses: [.done, .waiting]) }
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(recognizer.started, ["a.m4a"])
    await until("b starts after the limit") { recognizer.started == ["a.m4a", "b.m4a"] }
    recognizer.release("b.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testDictationRefusalWithoutRunningFileIsForgotten() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer, dictationWait: .seconds(30))
    session.dictationWanted()
    session.enqueue(urls("a.m4a"))
    await until("a starts at once") { recognizer.started == ["a.m4a"] }
    recognizer.release("a.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  private func session(
    _ session: FileTranscriptionSession, hasStatuses expected: [FileQueueItem.Status]
  ) -> Bool {
    statuses(session) == expected
  }

  @MainActor
  func testAuditAndCandidatesStayAndExportDoesNotAllowUnloadingEdits() async {
    let recognizer = GateRecognizer()
    recognizer.returnAuditAndCandidates()
    let session = makeSession(recognizer, store: Store())
    session.identifySpeakers = true
    session.enqueue(urls("a.m4a", "b.m4a"))
    recognizer.release("a.m4a")
    recognizer.release("b.m4a")
    await until("done") { self.statuses(session) == [.done, .done] }
    XCTAssertNil(session.items[0].transcript, "the saved transcript left memory")
    XCTAssertNotNil(session.items[0].audit)
    XCTAssertEqual(session.items[0].splitCandidates.count, 1)
    XCTAssertEqual(session.items[0].reviewCandidates.count, 1)
    session.select(session.items[0].id)
    XCTAssertEqual(session.splitCandidates.count, 1)
    session.assignSpeaker(0, "S9")
    session.didExportSelected()
    XCTAssertFalse(session.unsaved, "the export removes the quit warning")
    session.select(session.items[1].id)
    session.select(session.items[0].id)
    XCTAssertEqual(session.transcript?.segments.first?.speakerID, "S9", "the edit is not unloaded")
  }

  @MainActor
  func testQuitPathThatBlocksTheMainThreadDoesNotSaveTheCancelledFile() async {
    let recognizer = GateRecognizer()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.prepareShutdown(saveCurrent: false)
    let gate = session.shutdownGate
    let opened = await withCheckedContinuation { continuation in
      DispatchQueue.global().async { continuation.resume(returning: Self.opens(gate)) }
    }
    XCTAssertTrue(opened)
    XCTAssertEqual(store.created, [])
  }

  @MainActor
  func testFileThatMissesTheQuitAllowanceIsNotSaved() async {
    let recognizer = GateRecognizer()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.prepareShutdown()
    session.abandonSave()
    await until("a ends") { self.statuses(session) == [.cancelled] }
    XCTAssertEqual(store.created, [])
  }

  func testQuitStartsFinalizingBeforeWaitingForFileAndAbandonsAtTheAllowance() {
    let calls = Mutex<[String]>([])
    AppServices.finishShutdown(
      afterFiles: DispatchSemaphore(value: 0), allowance: 0.2,
      abandon: { calls.withLock { $0.append("abandon") } },
      finalize: { last in calls.withLock { $0.append(last ? "last" : "first") } })
    XCTAssertEqual(calls.withLock { $0 }, ["first", "abandon", "last"])
  }

  func testQuitDoesNotAbandonAFileThatSavedInTime() {
    let calls = Mutex<[String]>([])
    let gate = DispatchSemaphore(value: 0)
    gate.signal()
    AppServices.finishShutdown(
      afterFiles: gate, allowance: 0.2,
      abandon: { calls.withLock { $0.append("abandon") } },
      finalize: { last in calls.withLock { $0.append(last ? "last" : "first") } })
    XCTAssertEqual(calls.withLock { $0 }, ["first", "last"])
  }

  @MainActor
  func testRefusalWithoutWaitingFileDoesNotDelayFilesAddedLater() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer, dictationWait: .seconds(30))
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.dictationWanted()
    session.enqueue(urls("b.m4a"))
    recognizer.release("a.m4a")
    await until("b starts at once") { recognizer.started == ["a.m4a", "b.m4a"] }
    recognizer.release("b.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testCancellingTheLastWaitingFileForgetsTheRefusal() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer, dictationWait: .seconds(30))
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.dictationWanted()
    session.cancel(session.items[1].id)
    session.enqueue(urls("c.m4a"))
    recognizer.release("a.m4a")
    await until("c starts at once") { recognizer.started == ["a.m4a", "c.m4a"] }
    recognizer.release("c.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testDictationThatTookTheModeButNeverRecordedKeepsTheRestOfTheWait() async {
    let recognizer = GateRecognizer()
    let modes = ModeCoordinator()
    let session = makeSession(recognizer, modes: modes, dictationWait: .milliseconds(600))
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.dictationWanted()
    recognizer.release("a.m4a")
    await until("a done") { self.session(session, hasStatuses: [.done, .waiting]) }
    let lease = modes.acquire(.dictation)
    try? await Task.sleep(for: .milliseconds(50))
    modes.release(lease)
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(recognizer.started, ["a.m4a"], "a refused start does not free the queue")
    await until("b starts after the original wait") { recognizer.started.count == 2 }
    recognizer.release("b.m4a")
    await until("done") { !session.busy }
  }

  @MainActor
  func testRetryRefusedByMissingModelKeepsThePartialResult() async {
    let recognizer = GateRecognizer()
    let models = Flag()
    let store = Store()
    let session = makeSession(recognizer, store: store, speakerModels: models)
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    recognizer.fail("a.m4a")
    await until("a failed") { self.statuses(session) == [.failed] }
    XCTAssertEqual(session.transcript?.segments.count, 1)
    models.value = false
    session.identifySpeakers = true
    session.retryFile()
    XCTAssertEqual(statuses(session), [.failed], "not requeued")
    XCTAssertEqual(session.transcript?.segments.count, 1, "the partial text is still there")
    XCTAssertNotNil(session.items[0].recordID)
  }

  @MainActor
  func testDeadlineStopsSavingEvenWhenTheFirstFinalizationRunsLong() async {
    let recognizer = GateRecognizer()
    let store = Store()
    let session = makeSession(recognizer, store: store)
    recognizer.ignoreCancel("a.m4a")
    session.enqueue(urls("a.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    session.prepareShutdown(allowance: 0.1)
    try? await Task.sleep(for: .milliseconds(300))
    recognizer.release("a.m4a")
    await until("a ends") { self.statuses(session) == [.cancelled] }
    XCTAssertEqual(store.created, [], "a file that ends after the deadline is not saved")
  }

  func testLastQuitPassAfterALongFirstPassStillAbandonsAtTheAllowance() {
    let calls = Mutex<[String]>([])
    AppServices.finishShutdown(
      afterFiles: DispatchSemaphore(value: 0), allowance: 0.1,
      abandon: { calls.withLock { $0.append("abandon") } },
      finalize: { last in
        if !last { Thread.sleep(forTimeInterval: 0.3) }
        calls.withLock { $0.append(last ? "last" : "first") }
      })
    XCTAssertEqual(calls.withLock { $0 }, ["first", "abandon", "last"])
  }

  func testNoAudioFileRegistersAfterTheLastQuitPassTookItsList() throws {
    defer { HistoryAudioFile.reopenAdmission() }
    let liveBefore = HistoryAudioFile.active
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-admission-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let reached = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let outcome = Mutex<String?>(nil)
    let done = expectation(description: "copy ended")
    DispatchQueue.global().async {
      do {
        _ = try HistoryAudioFile(
          kind: .file, directory: folder,
          freeBytes: { _ in
            reached.signal()
            proceed.wait()
            return nil
          })
        outcome.withLock { $0 = "created" }
      } catch is HistoryAudioFile.AdmissionClosedError {
        outcome.withLock { $0 = "refused" }
      } catch {
        outcome.withLock { $0 = "other" }
      }
      done.fulfill()
    }
    XCTAssertEqual(reached.wait(timeout: .now() + 5), .success)
    HistoryAudioFile.finalizeAllBeforeExit(closeAdmission: true)
    proceed.signal()
    wait(for: [done], timeout: 5)
    XCTAssertEqual(outcome.withLock { $0 }, "refused")
    XCTAssertNil(HistoryAudioFile.make(kind: .file, directory: folder), "closed for good")
    XCTAssertEqual(HistoryAudioFile.active, liveBefore, "the refused copy never registered")
  }

  @MainActor
  func testCancelledRetryLeavesMemoryAfterItIsNoLongerSelected() async {
    let recognizer = GateRecognizer()
    let session = makeSession(recognizer, store: Store())
    session.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    recognizer.fail("a.m4a")
    await until("b starts") { recognizer.started == ["a.m4a", "b.m4a"] }
    session.select(session.items[0].id)
    XCTAssertNotNil(session.transcript, "the saved partial result loaded")
    recognizer.heal("a.m4a")
    session.retryFile()
    XCTAssertEqual(session.items.map(\.name), ["b.m4a", "a.m4a"])
    let retried = session.items[1].id
    session.select(session.items[0].id)
    XCTAssertNotNil(session.items[1].transcript, "a waiting file keeps its old result")
    session.cancel(retried)
    XCTAssertNil(session.items[1].transcript, "cancelled and unselected: back to History only")
    recognizer.release("b.m4a")
    await until("done") { !session.busy }
  }

  private final class FakeCapture: DictationCapturing {
    var count: Int { 0 }
    var level: Float { 0 }
    var stalled: Bool { false }
    func drain() -> [Float] { [] }
    func attach(sink: @escaping @Sendable ([Float]) -> Void) {}
    func erase() {}
    func start(deviceID: String, requestID: UUID) async throws {}
    func stop(requestID: UUID, discard: Bool) async {}
    func stopAndDrain(requestID: UUID) async -> [Float] { [] }
  }

  private final class FakePipeline: DictationRecognizingPipeline {
    func append(samples: [Float], at start: Double) -> Bool { true }
    func finish(completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void) {
      Task { @MainActor in completion(.success(())) }
    }
    func cancel() {}
    func waitForDrain() async {}
    func requestPreview(completion: @escaping @MainActor @Sendable (String, Int) -> Void) -> Bool {
      false
    }
    func cancelPreview() -> PreviewPassState { .idle }
  }

  private final class FakeDictationRecognizer: DictationRecognizing {
    func makeDictationPipeline(
      onUpdate: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void,
      onFailure: @escaping @MainActor @Sendable (Error) -> Void
    ) async throws -> any DictationRecognizingPipeline { FakePipeline() }
  }

  @MainActor
  private func makeDictation(modes: ModeCoordinator) -> DictationSession {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let preferences = Preferences(storage: UserDefaultsPreferences(defaults: defaults))
    preferences.saveHistory = false
    preferences.saveAudio = false
    let session = DictationSession(
      preferences: preferences, hotkeys: Hotkeys(accessibility: { false }, tapDriver: .inert),
      recognizer: FakeDictationRecognizer(),
      makeAudio: { _ in FakeCapture() },
      workflow: DictationWorkflow(modes: modes, writer: { Store() }),
      historySaved: {}, historySaveFailed: { _ in })
    session.ready = { true }
    session.microphoneAuthorized = { true }
    session.accessibilityGranted = { true }
    return session
  }

  @MainActor
  func testDictationSessionReportsRefusalAndRecordingStartToTheQueue() async {
    let recognizer = GateRecognizer()
    let modes = ModeCoordinator()
    let files = makeSession(recognizer, modes: modes, dictationWait: .milliseconds(400))
    let dictation = makeDictation(modes: modes)
    dictation.onBlockedByFile = { [weak files] in files?.dictationWanted() }
    let recordingStarts = Counter()
    dictation.onRecordingStarted = { [weak files] in
      recordingStarts.increment()
      files?.dictationRecordingStarted()
    }
    files.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    dictation.start(handsFree: true)
    XCTAssertEqual(recordingStarts.value, 0, "refused while the file runs")
    recognizer.release("a.m4a")
    await until("a done") { self.session(files, hasStatuses: [.done, .waiting]) }
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(recognizer.started, ["a.m4a"], "the refusal held the next file")
    dictation.start(handsFree: true)
    await until("dictation records") { recordingStarts.value == 1 }
    try? await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(recognizer.started, ["a.m4a"], "no time limit while it records")
    dictation.cancel()
    await until("b starts after dictation") { recognizer.started == ["a.m4a", "b.m4a"] }
    recognizer.release("b.m4a")
    await until("done") { !files.busy }
  }

  @MainActor
  func testQueueStartsNextFileAtTheOriginalDeadlineAfterAFailedDictationStart() async {
    let recognizer = GateRecognizer()
    let modes = ModeCoordinator()
    let files = makeSession(recognizer, modes: modes, dictationWait: .milliseconds(600))
    files.enqueue(urls("a.m4a", "b.m4a"))
    await until("a starts") { recognizer.started == ["a.m4a"] }
    files.dictationWanted()
    recognizer.release("a.m4a")
    let clock = ContinuousClock()
    let fileEnded = clock.now
    await until("a done") { self.session(files, hasStatuses: [.done, .waiting]) }
    try? await Task.sleep(for: .milliseconds(300))
    let lease = modes.acquire(.dictation)
    try? await Task.sleep(for: .milliseconds(150))
    modes.release(lease)
    await until("b starts") { recognizer.started.count == 2 }
    let waited = clock.now - fileEnded
    XCTAssertLessThan(waited, .milliseconds(950), "the failed start did not restart the 600 ms")
    XCTAssertGreaterThanOrEqual(waited, .milliseconds(550))
    recognizer.release("b.m4a")
    await until("done") { !files.busy }
  }
}
