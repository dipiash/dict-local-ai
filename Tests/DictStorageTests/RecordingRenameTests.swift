import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

final class RecordingRenameTests: XCTestCase {
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: folder)
  }

  private func openStore() throws -> RecordingStore {
    try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
  }

  private func finished(
    _ store: RecordingStore, source: String = "Auto title", category: RecordingCategory = .file
  ) throws -> UUID {
    var document = FileTranscript(source: source, duration: 2)
    document.complete = true
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello")]
    return try store.create(document, category: category)
  }

  private func title(_ store: RecordingStore, _ id: UUID) throws -> String? {
    try store.list(category: nil).first { $0.id == id }?.title
  }

  func testRenameChangesTheListedTitleAndKeepsTheContent() throws {
    let store = try openStore()
    let id = try finished(store)
    let before = try XCTUnwrap(store.list(category: nil).first)

    XCTAssertEqual(try store.rename(id, to: "Weekly sync"), "Weekly sync")

    let after = try XCTUnwrap(store.list(category: nil).first)
    XCTAssertEqual(after.title, "Weekly sync")
    XCTAssertGreaterThanOrEqual(after.updatedAt, before.updatedAt)
    XCTAssertEqual(try store.load(id)?.segments.map(\.text), ["Hello"])
    XCTAssertEqual(try store.load(id)?.source, "Auto title")
  }

  func testRenameWorksForDictationMeetingAndFile() throws {
    let store = try openStore()
    for category in RecordingCategory.allCases {
      let id = try finished(store, category: category)
      let name = "Named \(category.rawValue)"
      XCTAssertEqual(try store.rename(id, to: name), name)
      XCTAssertEqual(try title(store, id), name)
    }
  }

  func testNameSurvivesReopeningTheDatabase() throws {
    var store: RecordingStore? = try openStore()
    let id = try finished(try XCTUnwrap(store))
    try store?.rename(id, to: "Kept")
    store = nil

    let reopened = try openStore()

    XCTAssertEqual(try title(reopened, id), "Kept")
  }

  func testEdgeWhitespaceIsTrimmedAndInnerSpacesStay() throws {
    let store = try openStore()
    let id = try finished(store)

    XCTAssertEqual(try store.rename(id, to: " \n  Two  words \t "), "Two  words")
    XCTAssertEqual(try title(store, id), "Two  words")
  }

  func testEmptyOrBlankNameRestoresTheAutomaticTitle() throws {
    let store = try openStore()
    let id = try finished(store, source: "Meeting 10:30")
    try store.rename(id, to: "Custom")

    XCTAssertEqual(try store.rename(id, to: "   "), "Meeting 10:30")
    XCTAssertEqual(try title(store, id), "Meeting 10:30")
    try store.rename(id, to: "Custom again")
    XCTAssertEqual(try store.rename(id, to: ""), "Meeting 10:30")
  }

  func testTitleOfExactlyTheMaximumLengthIsAcceptedAndLongerIsRejected() throws {
    let store = try openStore()
    let id = try finished(store)
    let longest = String(repeating: "я", count: RecordingTitle.maximumLength)

    XCTAssertEqual(try store.rename(id, to: longest), longest)
    XCTAssertThrowsError(try store.rename(id, to: longest + "x")) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .invalidTitle)
    }
    XCTAssertEqual(try title(store, id), longest)
  }

  func testPaddingDoesNotCountTowardTheLength() throws {
    let store = try openStore()
    let id = try finished(store)
    let longest = String(repeating: "a", count: RecordingTitle.maximumLength)

    XCTAssertEqual(try store.rename(id, to: "  " + longest + "  "), longest)
  }

  func testUnknownRecordFailsWithMissingRecord() throws {
    let store = try openStore()

    XCTAssertThrowsError(try store.rename(UUID(), to: "Name")) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .missingRecord)
    }
  }

  func testRecordInProgressIsNotRenamedAndKeepsItsTitle() throws {
    let store = try openStore()
    let id = try store.create(
      FileTranscript(source: "Running", duration: 0), category: .meeting)

    XCTAssertThrowsError(try store.rename(id, to: "New")) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .inProgress)
    }
    XCTAssertEqual(try title(store, id), "Running")
  }

  func testRecordBecomesRenameableAfterItFinishes() throws {
    let store = try openStore()
    let id = try store.create(FileTranscript(source: "Running", duration: 0), category: .meeting)
    try store.finish(id, duration: 3, complete: true)

    XCTAssertEqual(try store.rename(id, to: "Done"), "Done")
  }

  func testSavingTheDraftKeepsTheChosenName() throws {
    let store = try openStore()
    let history = RecordingHistory(repository: { store })
    let id = try finished(store)
    try store.rename(id, to: "Mine")
    var draft = HistoryDraft(id: id, document: try history.load(id))
    draft.editSegment(0, text: "Edited")

    XCTAssertTrue(try history.saveDraft(draft))

    XCTAssertEqual(try title(store, id), "Mine")
    XCTAssertEqual(try store.load(id)?.segments.first?.text, "Edited")
  }

  func testSavingWithoutARenameStillFollowsTheDocumentSource() throws {
    let store = try openStore()
    let id = try finished(store, source: "Original")
    var replacement = FileTranscript(source: "Replaced source", duration: 2)
    replacement.complete = true

    try store.replace(id, transcript: replacement)

    XCTAssertEqual(try title(store, id), "Replaced source")
  }

  func testRestoredTitleFollowsLaterSavesAgain() throws {
    let store = try openStore()
    let id = try finished(store, source: "Original")
    try store.rename(id, to: "Mine")
    try store.rename(id, to: "")
    var replacement = FileTranscript(source: "Original", duration: 2)
    replacement.complete = true

    try store.replace(id, transcript: replacement)

    XCTAssertEqual(try title(store, id), "Original")
  }

  func testHistoryRenameGoesThroughTheRepository() throws {
    let store = try openStore()
    let history = RecordingHistory(repository: { store })
    let id = try finished(store)

    XCTAssertEqual(try history.rename(id, to: " Via history "), "Via history")
    XCTAssertEqual(try history.recent().first?.title, "Via history")
  }

  func testInterruptedMeetingStaysInHistoryAndCanBeRenamed() throws {
    let store = try openStore()
    let id = try store.create(FileTranscript(source: "Running", duration: 0), category: .meeting)
    try store.finish(id, duration: 3, complete: false)

    let summary = try XCTUnwrap(store.list(category: nil).first)
    XCTAssertFalse(summary.complete)
    XCTAssertTrue(summary.interrupted)
    XCTAssertTrue(summary.canRename)
    XCTAssertEqual(try store.rename(id, to: "Recovered"), "Recovered")
  }

  func testRunningMeetingIsNotRenameableInTheSummaryEither() throws {
    let store = try openStore()
    _ = try store.create(FileTranscript(source: "Running", duration: 0), category: .meeting)

    XCTAssertFalse(try XCTUnwrap(store.list(category: nil).first).canRename)
  }

  func testCancelledFileWithPartialTextCanBeRenamed() throws {
    let store = try openStore()
    var document = FileTranscript(source: "partial.wav", duration: 10)
    document.complete = false
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello")]
    let id = try store.create(document, category: .file)

    XCTAssertTrue(try XCTUnwrap(store.list(category: nil).first).canRename)
    XCTAssertEqual(try store.rename(id, to: "Partial"), "Partial")
  }

  func testIncompleteDictationCanBeRenamed() throws {
    let store = try openStore()
    var document = FileTranscript(source: "Dictation", duration: 1)
    document.complete = false
    let id = try store.create(document, category: .dictation)

    XCTAssertEqual(try store.rename(id, to: "Note"), "Note")
  }
}
