import DictApplication
import Foundation
import Synchronization
import XCTest

@testable import DictCore

final class DictationCompletionTests: XCTestCase {
  private var transcript: FileTranscript {
    var document = FileTranscript(source: "Dictation", duration: 0)
    document.segments = [
      TranscriptSegment(start: 0, end: 1, text: "First."),
      TranscriptSegment(start: 1, end: 2, text: "Second."),
    ]
    return document
  }

  @MainActor
  func testCompletionSavesBeforePasteAndDoesNotRetryUnconfirmedDelivery() async throws {
    let completion = try XCTUnwrap(DictationCompletion(transcript: transcript, duration: 3))
    let writer = TestRecordingWriter()
    let workflow = DictationWorkflow(modes: ModeCoordinator(), writer: { writer })
    let (delivery, history) = workflow.finish(
      completion, saveHistory: true,
      insert: { text in
        let record = writer.saved.withLock { $0 }
        XCTAssertEqual(record?.duration, 3)
        XCTAssertEqual(record?.complete, true)
        XCTAssertEqual(text, "First. Second.")
        return .pasteRequested
      },
      insertInEditor: { _ in
        XCTFail("Unexpected editor insertion")
        return false
      },
      copy: { _ in
        XCTFail("Unexpected clipboard fallback")
        return false
      })
    XCTAssertEqual(delivery, .pasteRequested)
    guard case .success? = history else { return XCTFail("Expected history save") }
  }

  @MainActor
  func testReplacementTextIsPastedWhileHistoryKeepsTheRecognizedText() async throws {
    let completion = try XCTUnwrap(DictationCompletion(transcript: transcript, duration: 3))
    let writer = TestRecordingWriter()
    let workflow = DictationWorkflow(modes: ModeCoordinator(), writer: { writer })
    let (delivery, _) = workflow.finish(
      completion, saveHistory: true, insertText: "Changed by a hook.",
      insert: { text in
        XCTAssertEqual(text, "Changed by a hook.")
        return .inserted
      },
      copy: { _ in false })
    XCTAssertEqual(delivery, .inserted)
    let saved = writer.saved.withLock { $0 }
    XCTAssertEqual(saved?.segments.map(\.text), ["First.", "Second."])
  }

  @MainActor
  func testUnavailableTargetFallsBackToEditorThenClipboard() async throws {
    let completion = try XCTUnwrap(DictationCompletion(transcript: transcript, duration: 3))
    let workflow = DictationWorkflow(
      modes: ModeCoordinator(), writer: { throw CancellationError() })
    XCTAssertEqual(
      workflow.finish(
        completion, saveHistory: false,
        insert: { _ in .unavailable }, insertInEditor: { _ in true },
        copy: { _ in
          XCTFail("Unexpected clipboard fallback")
          return false
        }
      ).delivery,
      .inserted)
    XCTAssertEqual(
      workflow.finish(
        completion, saveHistory: false,
        insertInEditor: { _ in false },
        copy: { $0 == "First. Second." }
      ).delivery,
      .copied)
    XCTAssertEqual(
      workflow.finish(completion, saveHistory: false, copy: { _ in false }).delivery,
      .retained)
  }

  @MainActor
  func testFinalClipboardOutcomesNeverRetryThePasteboard() async throws {
    let completion = try XCTUnwrap(DictationCompletion(transcript: transcript, duration: 3))
    let workflow = DictationWorkflow(modes: ModeCoordinator(), writer: { TestRecordingWriter() })
    let cases: [(TextInsertionOutcome, DictationCompletion.Delivery)] = [
      (.copied, .copied), (.retained, .retained),
    ]
    for (outcome, expected) in cases {
      let result = workflow.finish(
        completion, saveHistory: true, insert: { _ in outcome },
        insertInEditor: { _ in
          XCTFail("Unexpected editor fallback")
          return false
        },
        copy: { _ in
          XCTFail("Unexpected clipboard fallback")
          return false
        })
      XCTAssertEqual(result.delivery, expected)
      guard case .success? = result.history else { return XCTFail("Expected history save") }
    }
  }

  @MainActor
  func testHistoryFailureStillDeliversTheResult() async throws {
    let completion = try XCTUnwrap(DictationCompletion(transcript: transcript, duration: 3))
    let workflow = DictationWorkflow(
      modes: ModeCoordinator(), writer: { throw CancellationError() })
    let (delivery, history) = workflow.finish(
      completion, saveHistory: true, copy: { $0 == "First. Second." })
    XCTAssertEqual(delivery, .copied)
    guard case .failure? = history else { return XCTFail("Expected history failure") }
  }

  func testMissingOrEmptyTranscriptHasNoResultToDeliver() {
    XCTAssertNil(DictationCompletion(transcript: nil, duration: 1))
    XCTAssertNil(
      DictationCompletion(transcript: FileTranscript(source: "Empty", duration: 0), duration: 1))
  }
}

private final class TestRecordingWriter: RecordingWriter {
  let saved = Mutex<FileTranscript?>(nil)

  func create(
    _ transcript: FileTranscript, category: RecordingCategory, id: UUID, date: Date
  ) throws -> UUID {
    XCTAssertEqual(category, .dictation)
    saved.withLock { $0 = transcript }
    return id
  }
}

final class DictationLimitTests: XCTestCase {
  @MainActor
  func testDictationRunsUpToThreeHours() async {
    let workflow = DictationWorkflow(modes: ModeCoordinator(), writer: { TestRecordingWriter() })
    let hour = 3_600
    XCTAssertEqual(DictationWorkflow.maximumSeconds, 3 * hour)
    XCTAssertEqual(AudioWindow.maximumSamples, 3 * hour * 16_000)
    XCTAssertFalse(workflow.shouldFinish(elapsed: 30 * 60, sampleCount: 30 * 60 * 16_000))
    XCTAssertFalse(workflow.shouldFinish(elapsed: 3 * hour - 1, sampleCount: 0))
    XCTAssertTrue(workflow.shouldFinish(elapsed: 3 * hour, sampleCount: 0))
    XCTAssertTrue(workflow.shouldFinish(elapsed: 0, sampleCount: 3 * hour * 16_000))
  }
}
