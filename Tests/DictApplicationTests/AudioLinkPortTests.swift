import DictCore
import Foundation
import Synchronization
import XCTest

@testable import DictApplication

final class AudioLinkPortTests: XCTestCase {
  private final class Writer: RecordingWriter {
    let linked = Mutex<[String]>([])
    let created = Mutex<[UUID]>([])

    func create(
      _ transcript: FileTranscript, category: RecordingCategory, id: UUID, date: Date
    ) throws -> UUID {
      created.withLock { $0.append(id) }
      return id
    }

    func setAudioReference(id: UUID, name: String) throws {
      linked.withLock { $0.append("\(id.uuidString):\(name)") }
    }
  }

  @MainActor
  func testBothWorkflowsLinkTheAudioToTheRecordTheyCreated() async throws {
    let writer = Writer()
    let dictation = DictationWorkflow(modes: ModeCoordinator(), writer: { writer })
    let files = FileTranscriptionWorkflow(modes: ModeCoordinator(), writer: { writer })
    let dictationID = UUID()
    let fileID = UUID()
    var document = FileTranscript(source: "Test", duration: 1)
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "text")]
    document.processedUntil = 1
    let completion = try XCTUnwrap(DictationCompletion(transcript: document, duration: 1))
    _ = dictation.finish(completion, saveHistory: true, id: dictationID, copy: { _ in true })
    XCTAssertTrue(try files.saveIfEligible(document, enabled: true, id: fileID))

    try dictation.linkAudio("a.m4a", to: dictationID)
    try files.linkAudio("b.m4a", to: fileID)
    XCTAssertEqual(writer.created.withLock { $0 }, [dictationID, fileID])
    XCTAssertEqual(
      writer.linked.withLock { $0 },
      ["\(dictationID.uuidString):a.m4a", "\(fileID.uuidString):b.m4a"])
  }

  func testLinkingCanRunOffTheMainActor() async throws {
    let writer = Writer()
    let workflow = await MainActor.run {
      DictationWorkflow(modes: ModeCoordinator(), writer: { writer })
    }
    let id = UUID()
    try await Task.detached { try workflow.linkAudio("c.m4a", to: id) }.value
    XCTAssertEqual(writer.linked.withLock { $0 }, ["\(id.uuidString):c.m4a"])
  }

  @MainActor
  func testAWriterWithoutTheLinkOperationIgnoresTheRequest() async throws {
    final class Plain: RecordingWriter {
      func create(
        _ transcript: FileTranscript, category: RecordingCategory, id: UUID, date: Date
      ) throws -> UUID { id }
    }
    let plain = Plain()
    XCTAssertNoThrow(
      try DictationWorkflow(modes: ModeCoordinator(), writer: { plain }).linkAudio("a", to: UUID()))
  }
}
