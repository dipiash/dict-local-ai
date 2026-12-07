import DictApplication
import DictCore
import DictStorage
import XCTest

@testable import DictLocalAI

@MainActor
final class HistoryActiveDictationTests: IsolatedTestCase {
  private func makeStore() async throws -> (HistoryStore, RecordingStore, UUID, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let recordings = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    var document = FileTranscript(source: "Dictation", duration: 2)
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "live")]
    let id = try recordings.create(document, category: .dictation)
    let store = HistoryStore(history: RecordingHistory(repository: { recordings }))
    try await Task.sleep(for: .milliseconds(300))
    return (store, recordings, id, folder)
  }

  func testRecordingDictationCannotBeDeletedRenamedOrClearedAndIsFreeAfterwards() async throws {
    let (store, recordings, id, folder) = try await makeStore()
    defer { try? FileManager.default.removeItem(at: folder) }
    store.activeDictationID = { id }

    store.delete(id)
    XCTAssertNotNil(try recordings.load(id), "The running dictation was deleted")
    XCTAssertFalse(store.rename(id, to: "Mine"))
    store.clear()
    XCTAssertNotNil(try recordings.load(id), "Clearing history removed the running dictation")
    store.clear(category: .dictation)
    XCTAssertNotNil(try recordings.load(id))
    XCTAssertNotNil(store.error)

    store.activeDictationID = { nil }
    store.clear(category: .dictation)
    XCTAssertNil(try recordings.load(id))
  }

  func testClearingAnotherCategoryIsAllowedWhileADictationRecords() async throws {
    let (store, recordings, id, folder) = try await makeStore()
    defer { try? FileManager.default.removeItem(at: folder) }
    store.activeDictationID = { id }
    store.clear(category: .meeting)
    XCTAssertNotNil(try recordings.load(id))
    XCTAssertNil(store.error)
  }
}
