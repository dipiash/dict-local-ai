import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

final class HistoryChangeTokenTests: XCTestCase {
  func testTokenTracksLocalAndExternalWritesButNotReads() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("history.sqlite")
    let store = try RecordingStore(url: url)
    let other = try RecordingStore(url: url)
    let initial = try XCTUnwrap(store.historyChangeToken())
    _ = try store.list()
    XCTAssertEqual(try store.historyChangeToken(), initial)
    let transcript = FileTranscript(source: "Synthetic recording", duration: 1)
    _ = try store.create(transcript, category: .dictation)
    let local = try XCTUnwrap(store.historyChangeToken())
    XCTAssertNotEqual(local.localChanges, initial.localChanges)
    _ = try other.create(transcript, category: .file)
    let external = try XCTUnwrap(store.historyChangeToken())
    XCTAssertNotEqual(external.externalVersion, local.externalVersion)
    XCTAssertEqual(external.localChanges, local.localChanges)
  }
}
