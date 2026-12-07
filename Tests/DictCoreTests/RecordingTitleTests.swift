import DictCore
import XCTest

final class RecordingTitleTests: XCTestCase {
  func testExportNameUsesTheTitleWithoutForbiddenCharacters() {
    XCTAssertEqual(RecordingTitle.fileBasename("Итоги встречи"), "Итоги встречи")
    XCTAssertEqual(RecordingTitle.fileBasename(" a/b\\c:d*e?\"f<g>h|i "), "a b c d e f g h i")
  }

  func testExportNameIsBoundedAndDotsAreTrimmed() {
    let long = String(repeating: "x", count: 500)
    XCTAssertEqual(RecordingTitle.fileBasename(long)?.count, 120)
    XCTAssertEqual(RecordingTitle.fileBasename("..hidden.."), "hidden")
  }

  func testEmptyOrUnusableTitleGivesNoName() {
    XCTAssertNil(RecordingTitle.fileBasename("   "))
    XCTAssertNil(RecordingTitle.fileBasename("///"))
    XCTAssertNil(RecordingTitle.fileBasename("..."))
  }

  func testOnlyARunningMeetingIsBeingWritten() {
    func written(_ category: RecordingCategory, _ complete: Bool, _ interrupted: Bool) -> Bool {
      RecordingTitle.isBeingWritten(
        category: category, complete: complete, interrupted: interrupted)
    }
    XCTAssertTrue(written(.meeting, false, false))
    XCTAssertFalse(written(.meeting, false, true))
    XCTAssertFalse(written(.file, false, false))
    XCTAssertFalse(written(.meeting, true, false))
  }
}
