import DictApplication
import DictCore
import DictStorage
import XCTest

@testable import DictLocalAI

@MainActor
final class HistoryRenameTests: IsolatedTestCase {
  private var folder: URL!

  override func setUp() async throws {
    try await super.setUp()
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: folder)
    try await super.tearDown()
  }

  private func makeStore(
    complete: Bool = true, category: RecordingCategory = .file
  ) async throws -> (HistoryStore, RecordingStore, UUID) {
    let recordings = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    var document = FileTranscript(source: "Auto", duration: 2)
    document.complete = complete
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "before")]
    let id = try recordings.create(document, category: category)
    let store = HistoryStore(history: RecordingHistory(repository: { recordings }))
    try await Task.sleep(for: .milliseconds(300))
    return (store, recordings, id)
  }

  func testRenameUpdatesTheListAtOnceAndAfterReload() async throws {
    let (store, _, id) = try await makeStore()
    store.selectDraft(id)

    XCTAssertTrue(store.rename(id, to: "  Planning  "))
    XCTAssertEqual(store.entries.first?.title, "Planning")

    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(store.entries.first?.title, "Planning")
    XCTAssertEqual(store.draftID, id)
    XCTAssertEqual(store.draftDocument?.segments.first?.text, "before")
    XCTAssertNil(store.error)
  }

  func testEmptyNameRestoresTheAutomaticTitleInTheList() async throws {
    let (store, _, id) = try await makeStore()
    store.rename(id, to: "Planning")

    XCTAssertTrue(store.rename(id, to: ""))

    XCTAssertEqual(store.entries.first?.title, "Auto")
  }

  func testRenameKeepsUnsavedEditsUsableAndSaveKeepsTheName() async throws {
    let (store, recordings, id) = try await makeStore()
    store.selectDraft(id)
    store.editDraftSegment(0, text: "after")

    XCTAssertTrue(store.rename(id, to: "Planning"))
    try await Task.sleep(for: .milliseconds(300))

    XCTAssertTrue(store.draftDirty)
    XCTAssertNotNil(store.linkContext)
    XCTAssertTrue(store.saveDraft())
    XCTAssertEqual(try recordings.list(category: nil).first?.title, "Planning")
    XCTAssertEqual(try recordings.load(id)?.segments.first?.text, "after")
  }

  func testRecordInProgressIsRefusedAndShowsAnError() async throws {
    let (store, _, id) = try await makeStore(complete: false, category: .meeting)

    XCTAssertFalse(store.rename(id, to: "Planning"))

    XCTAssertEqual(store.entries.first?.title, "Auto")
    XCTAssertNotNil(store.error)
  }

  func testTooLongNameIsRefusedAndTheTitleStays() async throws {
    let (store, _, id) = try await makeStore()

    XCTAssertFalse(
      store.rename(id, to: String(repeating: "a", count: RecordingTitle.maximumLength + 1)))

    XCTAssertEqual(store.entries.first?.title, "Auto")
    XCTAssertNotNil(store.error)
  }

  func testSuccessfulRenameClearsTheEarlierRenameFailure() async throws {
    let (store, _, id) = try await makeStore()
    store.rename(id, to: String(repeating: "a", count: RecordingTitle.maximumLength + 1))
    XCTAssertNotNil(store.error)

    XCTAssertTrue(store.rename(id, to: "Fine"))

    XCTAssertNil(store.error)
  }

  func testTitleChangeAloneDoesNotOutdateAnEditedDraftInAnotherModel() async throws {
    let (first, recordings, id) = try await makeStore()
    let second = HistoryStore(history: RecordingHistory(repository: { recordings }))
    try await Task.sleep(for: .milliseconds(300))
    second.selectDraft(id)
    second.editDraftSegment(0, text: "typing")

    XCTAssertTrue(first.rename(id, to: "Planning"))
    second.reload()
    try await Task.sleep(for: .milliseconds(300))

    XCTAssertNotNil(second.linkContext)
    XCTAssertTrue(second.draftDirty)
  }

  func testContentChangedBeforeReloadOutdatesTheEditedDraftAfterRename() async throws {
    let (store, recordings, id) = try await makeStore()
    store.selectDraft(id)
    store.editDraftSegment(0, text: "typing")
    var other = try XCTUnwrap(recordings.load(id))
    other.segments = [TranscriptSegment(start: 0, end: 1, text: "changed elsewhere")]
    try recordings.replace(id, transcript: other)

    XCTAssertTrue(store.rename(id, to: "Planning"))
    try await Task.sleep(for: .milliseconds(300))

    XCTAssertNil(store.linkContext)
  }

  func testInterruptedMeetingCanBeRenamedInTheModel() async throws {
    let recordings = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let id = try recordings.create(FileTranscript(source: "Meet", duration: 0), category: .meeting)
    try recordings.finish(id, duration: 3, complete: false)
    let store = HistoryStore(history: RecordingHistory(repository: { recordings }))
    try await Task.sleep(for: .milliseconds(300))

    XCTAssertTrue(store.rename(id, to: "Standup"))
    XCTAssertEqual(store.entries.first?.title, "Standup")
  }

  func testNameWithPaddingThatFitsAfterTrimmingIsStoredWhole() async throws {
    let (store, recordings, id) = try await makeStore()
    let longest = String(repeating: "a", count: RecordingTitle.maximumLength)

    XCTAssertTrue(store.rename(id, to: " " + longest))

    XCTAssertEqual(try recordings.list(category: nil).first?.title, longest)
  }
}
