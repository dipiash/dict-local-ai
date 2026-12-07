import AVFoundation
import DictApplication
import DictCore
import DictStorage
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

private final class HeldCapture: DictationCapturing, @unchecked Sendable {
  private let lock = NSLock()
  private var sink: (@Sendable ([Float]) -> Void)?
  private var gate: CheckedContinuation<Void, Never>?
  private var released = false
  let tail: [Float]
  init(tail: [Float]) { self.tail = tail }
  var count: Int { 0 }
  var level: Float { 0 }
  var stalled: Bool { false }
  func drain() -> [Float] { [] }
  func erase() {}
  func start(deviceID: String, requestID: UUID) async throws {}
  func stop(requestID: UUID, discard: Bool) async {}
  func attach(sink: @escaping @Sendable ([Float]) -> Void) {
    lock.withLock { self.sink = sink }
  }
  func emit(_ samples: [Float]) { lock.withLock { sink }?(samples) }
  func stopAndDrain(requestID: UUID) async -> [Float] {
    await withCheckedContinuation { continuation in
      let now = lock.withLock { () -> Bool in
        if released { return true }
        gate = continuation
        return false
      }
      if now { continuation.resume() }
    }
    emit(tail)
    return []
  }
  func release() {
    let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      released = true
      defer { gate = nil }
      return gate
    }
    waiting?.resume()
  }
}

private final class GatedOutput: HistoryAudioOutput {
  let inner: any HistoryAudioOutput
  let gate: DispatchSemaphore
  init(inner: any HistoryAudioOutput, gate: DispatchSemaphore) {
    self.inner = inner
    self.gate = gate
  }
  func append(_ samples: ArraySlice<Float>, atFrame frame: Int64) throws {
    gate.wait()
    gate.signal()
    try inner.append(samples, atFrame: frame)
  }
  func finish() -> HistoryAudioFinish { inner.finish() }
  func cancel() { inner.cancel() }
}

private final class Counter: @unchecked Sendable { var value = 0 }

@MainActor
final class DictationRetentionTests: IsolatedTestCase {
  private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-retention-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
  }

  private func waitUntil(_ condition: () -> Bool, limit: TimeInterval = 10) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline {
      if condition() { return true }
      Thread.sleep(forTimeInterval: 0.05)
    }
    return condition()
  }

  private struct Stack {
    let journal: MeetingJournal
    let workflow: DictationWorkflow
    let recording: DictationRecording
    let id: UUID
    let database: URL
  }

  private func stack(_ folder: URL, keepsAudio: Bool = true) throws -> Stack {
    let database = folder.appendingPathComponent("recordings.sqlite3")
    let audioDirectory = HistoryAudioFile.directory(in: folder)
    let journal = MeetingJournal(directory: folder, category: .dictation)
    let workflow = DictationWorkflow(
      modes: ModeCoordinator(),
      writer: { try RecordingStore(url: database, audioDirectory: audioDirectory) },
      journal: journal)
    let recording = try XCTUnwrap(
      DictationRecording(
        keepsAudio: keepsAudio, link: { name, id in try workflow.linkAudio(name, to: id) },
        unlink: { id in try workflow.unlinkAudio(of: id) }, historyDirectory: audioDirectory,
        temporaryDirectory: folder.appendingPathComponent("temp")))
    var document = FileTranscript(source: "Dictation", duration: 0)
    document.audioFileInProgress = recording.pendingName
    let id = try XCTUnwrap(workflow.beginRecord(document, saveHistory: true))
    recording.bind(record: id)
    return Stack(
      journal: journal, workflow: workflow, recording: recording, id: id, database: database)
  }

  private func cleanup(_ stack: Stack, queue: DictationCleanupQueue, counter: Counter = Counter())
    -> DictationRecordCleanup
  {
    DictationRecordCleanup(workflow: stack.workflow, queue: queue, deleted: { counter.value += 1 })
  }

  private func queue(_ folder: URL) -> DictationCleanupQueue {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return DictationCleanupQueue(url: folder.appendingPathComponent("cleanup.json"))
  }

  private func speech(_ count: Int) -> [Float] { [Float](repeating: 0.2, count: count) }

  func testHistoryTurnedOffWhileRecordingRemovesTheRecordAndItsAudioOnSuccess() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      let queue = queue(folder)
      stack.recording.write(speech(48_000))
      let closed = await stack.recording.close().value
      XCTAssertTrue(closed)
      stack.journal.flush()
      XCTAssertNotNil(try stack.journal.read(stack.id)?.audioFile, "Precondition: file linked")

      cleanup(stack, queue: queue).delete(stack.id)
      stack.recording.succeeded(saveHistory: false, keepsAudio: true)

      XCTAssertNil(try stack.journal.read(stack.id))
      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: stack.recording.fileURL.path) })
      XCTAssertTrue(queue.pending.isEmpty)
    }
  }

  func testAudioTurnedOffWhileRecordingRemovesTheFileAndTheLinkOnSuccess() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      stack.recording.write(speech(48_000))
      let closed = await stack.recording.close().value
      XCTAssertTrue(closed)
      stack.journal.flush()
      XCTAssertNotNil(try stack.journal.read(stack.id)?.audioFile, "Precondition: file linked")

      stack.recording.succeeded(saveHistory: true, keepsAudio: false)

      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: stack.recording.fileURL.path) })
      XCTAssertTrue(
        waitUntil { (try? stack.journal.read(stack.id))?.audioFile == nil },
        "The record still names a file that is gone")
      XCTAssertNil(try stack.journal.read(stack.id)?.audioFileInProgress)
    }
  }

  func testAudioTurnedOffBeforeTheLinkWasWrittenLeavesNoLink() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      stack.recording.write(speech(48_000))
      stack.recording.succeeded(saveHistory: true, keepsAudio: false)

      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: stack.recording.fileURL.path) })
      _ = await stack.recording.close().value
      XCTAssertTrue(
        waitUntil {
          let record = try? stack.journal.read(stack.id)
          return record?.audioFile == nil && record?.audioFileInProgress == nil
        })
    }
  }

  func testUnlinkWaitsForTheRecordTheJournalHasNotCreatedYet() async throws {
    try await withFolder { folder in
      let held = DispatchSemaphore(value: 0)
      MeetingJournal.writer.async { held.wait() }
      let stack = try stack(folder)
      let unlinked = Task.detached { try? stack.workflow.unlinkAudio(of: stack.id) }
      try await Task.sleep(for: .milliseconds(200))
      held.signal()
      await unlinked.value
      stack.journal.flush()
      let record = try XCTUnwrap(stack.journal.read(stack.id))
      XCTAssertNil(record.audioFileInProgress, "The record names a file the dictation dropped")
      XCTAssertNil(record.audioFile)
      stack.recording.discard()
    }
  }

  func testHistoryTurnedOffAtAnInterruptionDropsTheRecordButKeepsTheFileForARetry() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      let queue = queue(folder)
      stack.recording.write(speech(48_000))
      stack.workflow.appendToRecord([TranscriptSegment(start: 0, end: 1, text: "Text.")], until: 1)

      let owned = cleanup(stack, queue: queue).interrupted(
        id: stack.id, recording: stack.recording, saveHistory: false, duration: 3)
      XCTAssertNil(owned)
      XCTAssertNil(try stack.journal.read(stack.id))

      let reader = await stack.recording.reader()
      XCTAssertNotNil(reader)
      stack.journal.flush()
      XCTAssertNil(try stack.journal.read(stack.id))
      XCTAssertTrue(FileManager.default.fileExists(atPath: stack.recording.fileURL.path))
      stack.recording.succeeded(saveHistory: false, keepsAudio: true)
      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: stack.recording.fileURL.path) })
    }
  }

  func testInterruptionWithHistoryOnKeepsTheRecordAsInterrupted() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      let owned = cleanup(stack, queue: queue(folder)).interrupted(
        id: stack.id, recording: stack.recording, saveHistory: true, duration: 3)
      XCTAssertEqual(owned, stack.id)
      stack.journal.flush()
      XCTAssertEqual(try stack.journal.read(stack.id)?.interrupted, true)
    }
  }

  func testTemporaryFolderIsPrivateOutsideBackupsAndTheFileIsPrivateFromTheStart() async throws {
    try await withFolder { folder in
      let temp = folder.appendingPathComponent("temp")
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: false, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder), temporaryDirectory: temp))
      let directory = try FileManager.default.attributesOfItem(atPath: temp.path)
      XCTAssertEqual(directory[.posixPermissions] as? Int, 0o700)
      XCTAssertTrue(PeopleDirectory.isExcludedFromBackup(temp))
      let file = try FileManager.default.attributesOfItem(atPath: recording.fileURL.path)
      XCTAssertEqual(file[.posixPermissions] as? Int, 0o600)
      recording.discard()
    }
  }

  func testTemporaryRecordingDoesNotStartWhenTheFolderCannotBePrepared() async throws {
    try await withFolder { folder in
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let blocker = folder.appendingPathComponent("temp")
      try Data([1]).write(to: blocker)
      let recording = DictationRecording(
        keepsAudio: false, link: nil,
        historyDirectory: HistoryAudioFile.directory(in: folder), temporaryDirectory: blocker)
      XCTAssertNil(recording, "A dictation without a private folder must not write audio")
    }
  }

  func testRetryAfterADelayedStopSeesTheTailOfTheCapture() async throws {
    try await withFolder { folder in
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      let capture = HeldCapture(tail: speech(16_000))
      capture.attach { recording.write($0) }
      capture.emit(speech(16_000))
      let stopper = DictationCaptureStop()
      stopper.begin(capture: capture, requestID: UUID(), recording: recording)

      let retry = Task { @MainActor () -> Int in
        await stopper.finished()
        _ = await recording.reader()
        return recording.sampleCount
      }
      try await Task.sleep(for: .milliseconds(200))
      capture.release()
      let seen = await retry.value
      XCTAssertEqual(seen, 32_000, "The retry read the file before the tail was in it")
    }
  }

  func testStopOfAnOldRequestTakesNothingFromTheNewRecording() async throws {
    let capture = AudioCapture(onInterruption: {})
    capture.captured.state.withLock { $0.pending = [0.1, 0.2, 0.3] }
    let taken = await capture.stopAndDrain(requestID: UUID())
    XCTAssertTrue(taken.isEmpty)
    XCTAssertEqual(capture.captured.state.withLock { $0.pending }, [0.1, 0.2, 0.3])
  }

  private func interruptedRecord(_ stack: Stack) throws {
    stack.workflow.appendToRecord(
      [TranscriptSegment(start: 0, end: 2, text: "Original text.")], until: 2)
    stack.workflow.interruptRecord(duration: 3)
    stack.journal.flush()
  }

  func testStartedRetryKeepsTheSavedTextWhenNothingElseHappens() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      try interruptedRecord(stack)
      stack.workflow.beginRetry(stack.id, with: FileTranscript(source: "Dictation", duration: 3))
      stack.workflow.appendToRecord([TranscriptSegment(start: 0, end: 1, text: "Part.")], until: 1)
      stack.journal.flush()
      let record = try XCTUnwrap(stack.journal.read(stack.id))
      XCTAssertEqual(record.segments.map(\.text), ["Original text."])
      XCTAssertEqual(record.interrupted, true)
    }
  }

  func testFailedReplacementKeepsTheSavedTextAndALaterOneReplacesItWhole() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      try interruptedRecord(stack)
      var retried = FileTranscript(source: "Dictation", duration: 3)
      stack.workflow.beginRetry(stack.id, with: retried)
      retried.segments = [TranscriptSegment(start: 0, end: 3, text: "Retried text.")]
      retried.processedUntil = 3
      let completion = try XCTUnwrap(DictationCompletion(transcript: retried, duration: 3))

      _ = try SQLiteShell.query(
        stack.database,
        "CREATE TRIGGER busy BEFORE UPDATE ON recordings BEGIN SELECT RAISE(ABORT, 'busy'); END")
      let failed = stack.workflow.finish(
        completion, saveHistory: true, id: stack.id, recordExists: true, copy: { _ in true })
      guard case .failure? = failed.history else { return XCTFail("Expected the save to fail") }
      XCTAssertEqual(
        try stack.journal.read(stack.id)?.segments.map(\.text), ["Original text."],
        "A failed replacement lost the saved text")

      _ = try SQLiteShell.query(stack.database, "DROP TRIGGER busy")
      stack.workflow.beginRetry(stack.id, with: retried)
      let done = stack.workflow.finish(
        completion, saveHistory: true, id: stack.id, recordExists: true, copy: { _ in true })
      guard case .success? = done.history else { return XCTFail("Expected the save to work") }
      stack.journal.flush()
      XCTAssertEqual(try stack.journal.read(stack.id)?.segments.map(\.text), ["Retried text."])
    }
  }

  func testFileThatRanOutOfSpaceReportsWhatItHoldsAndIsMarkedCut() async throws {
    try await withFolder { folder in
      let checks = Mutex(0)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp"),
          freeBytes: { _ in
            checks.withLock { count in
              count += 1
              return count <= 3 ? 10_000_000_000 : 0
            }
          }))
      for _ in 0..<4 { recording.write(speech(80_000)) }
      let closed = await recording.close().value
      XCTAssertTrue(closed, "What was written must still be a readable file")
      XCTAssertEqual(recording.sampleCount, 160_000, "Ten seconds were written, twenty offered")
      XCTAssertTrue(recording.truncated)
      XCTAssertFalse(recording.backlogged)
      let fed = try await recording.replay(session: RecognitionSession()) { _, _ in }
      XCTAssertEqual(fed, 160_000)
    }
  }

  func testCompleteFileIsNotMarkedCut() async throws {
    try await withFolder { folder in
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      recording.write(speech(80_000))
      _ = await recording.close().value
      XCTAssertEqual(recording.sampleCount, 80_000)
      XCTAssertFalse(recording.truncated)
    }
  }

  func testSlowConsumerAndSlowWriterKeepBothQueuesBoundedAndEndTheDictation() async throws {
    try await withFolder { folder in
      let gate = DispatchSemaphore(value: 0)
      let limit = 32_000
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp"), queueLimitFrames: limit,
          makeOutput: { url, _ in
            GatedOutput(
              inner: try AssetWriterAudioOutput(url: url, realTime: true, fragmentSeconds: 1),
              gate: gate)
          }))
      let interruptions = Counter()
      let capture = AudioCapture(
        onInterruption: { interruptions.value += 1 }, pendingLimit: 32_000)
      let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
      let converter = try XCTUnwrap(AVAudioConverter(from: format, to: format))
      let generation = UUID()
      capture.captured.state.withLock {
        $0.running = true
        $0.generation = generation
      }
      capture.attach { recording.write($0) }
      let tap = AudioCapture.makeTap(
        captured: capture.captured, converter: converter, generation: generation,
        sampleRate: 16_000, interrupted: { interruptions.value += 1 })
      let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3_200))
      buffer.frameLength = 3_200
      for index in 0..<3_200 { buffer.floatChannelData![0][index] = 0.3 }

      var largestPending = 0
      var largestQueue = 0
      for tick in 0..<40 {
        tap(buffer, AVAudioTime(sampleTime: Int64(tick * 3_200), atRate: 16_000))
        largestPending = max(largestPending, capture.captured.state.withLock { $0.pending.count })
        largestQueue = max(largestQueue, recording.queuedFrameCount)
      }
      XCTAssertLessThanOrEqual(largestQueue, limit, "The write queue grew past its limit")
      XCTAssertLessThanOrEqual(
        largestPending, 32_000 + 3_200, "Unread audio grew past its limit")
      XCTAssertTrue(capture.stalled, "The capture must stop when nobody reads")
      XCTAssertTrue(recording.backlogged, "The file must stop when the disk cannot keep up")
      for _ in 0..<100 where interruptions.value == 0 {
        try await Task.sleep(for: .milliseconds(50))
      }
      XCTAssertGreaterThanOrEqual(interruptions.value, 1)

      gate.signal()
      recording.waitForWrites()
      let closed = await recording.close().value
      XCTAssertTrue(closed, "What was accepted must be saved")
      XCTAssertGreaterThan(recording.sampleCount, 0)
      XCTAssertLessThanOrEqual(recording.sampleCount, limit)
      XCTAssertTrue(recording.truncated)
    }
  }

  func testFailedDeletionKeepsTheIdTellsHistoryOnlyOnSuccessAndSurvivesARestart() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      stack.journal.flush()
      let queue = queue(folder)
      let counter = Counter()
      let cleanup = cleanup(stack, queue: queue, counter: counter)

      _ = try SQLiteShell.query(
        stack.database,
        "CREATE TRIGGER locked BEFORE DELETE ON recordings BEGIN SELECT RAISE(ABORT, 'locked'); END"
      )
      cleanup.delete(stack.id)
      XCTAssertEqual(queue.pending, [stack.id])
      XCTAssertEqual(counter.value, 0, "History was told about a record that is still there")
      XCTAssertNotNil(try stack.journal.read(stack.id))
      XCTAssertEqual(
        DictationCleanupQueue(url: folder.appendingPathComponent("cleanup.json")).pending,
        [stack.id])

      _ = try SQLiteShell.query(stack.database, "DROP TRIGGER locked")
      cleanup.retryPending()
      XCTAssertTrue(queue.pending.isEmpty)
      XCTAssertEqual(counter.value, 1)
      XCTAssertNil(try stack.journal.read(stack.id))
    }
  }

  func testRecordThatIsAlreadyGoneCountsAsDeleted() async throws {
    try await withFolder { folder in
      let stack = try stack(folder)
      stack.journal.flush()
      let queue = queue(folder)
      cleanup(stack, queue: queue).delete(UUID())
      XCTAssertTrue(queue.pending.isEmpty)
    }
  }
}
