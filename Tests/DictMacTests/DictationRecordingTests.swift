import AVFoundation
import DictApplication
import DictCore
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@MainActor
final class DictationRecordingTests: IsolatedTestCase {
  private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-dictation-\(UUID().uuidString)", isDirectory: true)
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

  private func makeTap(_ captured: CapturedAudio) throws -> (
    tap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void, buffer: AVAudioPCMBuffer
  ) {
    let generation = UUID()
    captured.state.withLock {
      $0.running = true
      $0.generation = generation
    }
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let converter = try XCTUnwrap(AVAudioConverter(from: format, to: format))
    let tap = AudioCapture.makeTap(
      captured: captured, converter: converter, generation: generation,
      sampleRate: 16_000, interrupted: nil)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3_200))
    buffer.frameLength = 3_200
    return (tap, buffer)
  }

  private func tone(_ buffer: AVAudioPCMBuffer, from start: Int) {
    let channel = buffer.floatChannelData![0]
    for index in 0..<Int(buffer.frameLength) {
      channel[index] = Float(sin(Double(start + index) * 0.05)) * 0.3
    }
  }

  func testLongDictationKeepsOnlyUnreadSamplesInMemory() async throws {
    try await withFolder { folder in
      let captured = CapturedAudio()
      let (tap, buffer) = try makeTap(captured)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      let ticks = 20 * 60 * 5
      var largest = 0
      var midFileSize = 0
      for tick in 0..<ticks {
        tone(buffer, from: tick * 3_200)
        tap(buffer, AVAudioTime(sampleTime: Int64(tick * 3_200), atRate: 16_000))
        largest = max(largest, captured.state.withLock { $0.pending.count })
        recording.write(
          captured.state.withLock { state in
            defer { state.pending = [] }
            return state.pending
          })
        if tick % 300 == 299 { recording.waitForWrites() }
        if tick == ticks / 2 {
          recording.waitForWrites()
          let size =
            (try? FileManager.default.attributesOfItem(atPath: recording.fileURL.path))?[
              .size] as? Int
          midFileSize = size ?? 0
        }
      }
      recording.waitForWrites()
      XCTAssertEqual(captured.state.withLock { $0.total }, ticks * 3_200)
      XCTAssertLessThanOrEqual(largest, 3_200, "More than one tick of audio was held in memory")
      XCTAssertEqual(recording.sampleCount, ticks * 3_200)
      XCTAssertGreaterThan(midFileSize, 0, "The file did not grow while recording")
      let closed = await recording.close().value
      XCTAssertTrue(closed)
    }
  }

  func testFileHoldsTheSamplesTheRecognizerHeardAndRetryReadsThemBack() async throws {
    try await withFolder { folder in
      let captured = CapturedAudio()
      let (tap, buffer) = try makeTap(captured)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil,
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      var heard: [Float] = []
      for tick in 0..<(3 * 60 * 5) {
        tone(buffer, from: tick * 3_200)
        tap(buffer, AVAudioTime(sampleTime: Int64(tick * 3_200), atRate: 16_000))
        let delta = captured.state.withLock { state in
          defer { state.pending = [] }
          return state.pending
        }
        heard += delta
        recording.write(delta)
        if tick % 300 == 299 { recording.waitForWrites() }
      }
      var replayed: [Float] = []
      var largestPiece = 0
      let fed = try await recording.replay(session: RecognitionSession(), piece: 64_000) {
        samples, start in
        XCTAssertEqual(start, replayed.count)
        largestPiece = max(largestPiece, samples.count)
        replayed += samples
      }
      XCTAssertEqual(fed, heard.count)
      XCTAssertLessThanOrEqual(largestPiece, 64_000)
      XCTAssertTrue(replayed == heard, "The file differs from what the recognizer heard")
    }
  }

  func testCancelledRecordingLeavesNoFile() async throws {
    try await withFolder { folder in
      let history = HistoryAudioFile.directory(in: folder)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: nil, historyDirectory: history,
          temporaryDirectory: folder.appendingPathComponent("temp")))
      recording.write([Float](repeating: 0.1, count: 32_000))
      recording.waitForWrites()
      XCTAssertTrue(FileManager.default.fileExists(atPath: recording.fileURL.path))
      recording.discard()
      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: recording.fileURL.path) })
    }
  }

  func testTemporaryFileIsPrivateOutsideHistoryAndDeletedWhenDone() async throws {
    try await withFolder { folder in
      let history = HistoryAudioFile.directory(in: folder)
      let temp = folder.appendingPathComponent("temp")
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: false, link: nil, historyDirectory: history, temporaryDirectory: temp))
      XCTAssertNil(recording.pendingName, "A temporary file must not be named in a record")
      recording.write([Float](repeating: 0.1, count: 32_000))
      recording.waitForWrites()
      XCTAssertEqual(recording.fileURL.deletingLastPathComponent().path, temp.path)
      let attributes = try FileManager.default.attributesOfItem(atPath: recording.fileURL.path)
      XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
      XCTAssertFalse(FileManager.default.fileExists(atPath: history.path))
      let reader = await recording.reader()
      XCTAssertNotNil(reader)
      recording.succeeded(saveHistory: true, keepsAudio: true)
      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: recording.fileURL.path) })
    }
  }

  func testTemporaryFilesLeftByACrashAreRemovedAtLaunch() async throws {
    try await withFolder { folder in
      let temp = DictationRecording.temporaryDirectory(in: folder)
      try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
      try Data([1, 2, 3]).write(to: temp.appendingPathComponent("left.m4a"))
      XCTAssertEqual(DictationRecording.removeTemporaryLeftovers(in: folder), 1)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temp.path), [])
      XCTAssertEqual(DictationRecording.removeTemporaryLeftovers(in: folder), 0)
    }
  }

  func testFinishedDictationIsCompleteAndItsAudioIsLinkedToTheRecord() async throws {
    try await withFolder { folder in
      let journal = MeetingJournal(directory: folder, category: .dictation)
      let workflow = DictationWorkflow(
        modes: ModeCoordinator(), writer: { throw CocoaError(.fileNoSuchFile) }, journal: journal)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: { name, id in try workflow.linkAudio(name, to: id) },
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      var document = FileTranscript(source: "Dictation", duration: 0)
      document.audioFileInProgress = recording.pendingName
      let id = try XCTUnwrap(
        workflow.beginRecord(document, saveHistory: true))
      recording.bind(record: id)
      recording.write([Float](repeating: 0.2, count: 48_000))
      let segment = TranscriptSegment(start: 0, end: 3, text: "Hello there.")
      workflow.appendToRecord([segment], until: 3)
      journal.flush()
      let live = try XCTUnwrap(journal.read(id))
      XCTAssertFalse(live.complete)
      XCTAssertEqual(live.segments.map(\.text), ["Hello there."])
      XCTAssertEqual(live.audioFileInProgress, recording.pendingName)

      recording.close()
      let finished = try XCTUnwrap(DictationCompletion(transcript: live, duration: 3))
      let result = workflow.finish(
        finished, saveHistory: true, id: id, recordExists: true, copy: { _ in true })
      guard case .success? = result.history else { return XCTFail("Expected a saved record") }
      let closed = await recording.close().value
      XCTAssertTrue(closed)
      journal.flush()
      let saved = try XCTUnwrap(journal.read(id))
      XCTAssertTrue(saved.complete)
      XCTAssertNil(saved.interrupted)
      XCTAssertEqual(saved.audioFile, recording.fileURL.lastPathComponent)
      XCTAssertNil(saved.audioFileInProgress)
    }
  }

  func testCancelledDictationRemovesItsRecordAndFile() async throws {
    try await withFolder { folder in
      let journal = MeetingJournal(directory: folder, category: .dictation)
      let workflow = DictationWorkflow(
        modes: ModeCoordinator(), writer: { throw CocoaError(.fileNoSuchFile) }, journal: journal)
      let recording = try XCTUnwrap(
        DictationRecording(
          keepsAudio: true, link: { name, id in try workflow.linkAudio(name, to: id) },
          historyDirectory: HistoryAudioFile.directory(in: folder),
          temporaryDirectory: folder.appendingPathComponent("temp")))
      var document = FileTranscript(source: "Dictation", duration: 0)
      document.audioFileInProgress = recording.pendingName
      let id = try XCTUnwrap(workflow.beginRecord(document, saveHistory: true))
      recording.bind(record: id)
      recording.write([Float](repeating: 0.2, count: 48_000))
      try workflow.deleteRecord(id)
      recording.discard()
      XCTAssertNil(try journal.read(id))
      XCTAssertTrue(
        waitUntil { !FileManager.default.fileExists(atPath: recording.fileURL.path) })
    }
  }

  func testInterruptedDictationKeepsItsTextAndCanBeRetriedIntoTheSameRecord() async throws {
    try await withFolder { folder in
      let journal = MeetingJournal(directory: folder, category: .dictation)
      let workflow = DictationWorkflow(
        modes: ModeCoordinator(), writer: { throw CocoaError(.fileNoSuchFile) }, journal: journal)
      let id = try XCTUnwrap(
        workflow.beginRecord(FileTranscript(source: "Dictation", duration: 0), saveHistory: true))
      workflow.appendToRecord([TranscriptSegment(start: 0, end: 1, text: "Partial.")], until: 1)
      workflow.interruptRecord(duration: 2)
      journal.flush()
      let interrupted = try XCTUnwrap(journal.read(id))
      XCTAssertEqual(interrupted.interrupted, true)
      XCTAssertEqual(interrupted.segments.map(\.text), ["Partial."])

      var retried = FileTranscript(source: "Dictation", duration: 2)
      workflow.beginRetry(id, with: retried)
      retried.segments = [TranscriptSegment(start: 0, end: 2, text: "Whole text.")]
      retried.processedUntil = 2
      let completion = try XCTUnwrap(DictationCompletion(transcript: retried, duration: 2))
      let result = workflow.finish(
        completion, saveHistory: true, id: id, recordExists: true, copy: { _ in true })
      guard case .success? = result.history else { return XCTFail("Expected a saved record") }
      journal.flush()
      let done = try XCTUnwrap(journal.read(id))
      XCTAssertTrue(done.complete)
      XCTAssertNil(done.interrupted)
      XCTAssertEqual(done.segments.map(\.text), ["Whole text."])
    }
  }
}
