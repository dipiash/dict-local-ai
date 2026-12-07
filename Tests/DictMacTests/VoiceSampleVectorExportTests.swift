import Foundation
import XCTest

@testable import DictLocalAI

final class VoiceSampleVectorExportTests: IsolatedTestCase {
  private let temporary = FileManager.default.temporaryDirectory
  private let flag = VoiceSampleAnalysisArguments.exportFlag

  private func allowed(_ environment: [String: String]) -> Bool {
    VoiceSampleAnalysisArguments.exportsVectors(
      environment: environment, temporaryDirectory: temporary)
  }

  func testOneDataDirectoryVariableNeverExportsVectors() {
    let inTemp = temporary.appendingPathComponent("dict-ui-x").path
    XCTAssertFalse(allowed(["DICT_DATA_DIR": inTemp]))
    XCTAssertFalse(allowed(["DICT_DATA_DIR": "/Users/someone/Library/Application Support/Dict"]))
  }

  func testTheFlagAloneNeverExportsVectors() {
    XCTAssertFalse(allowed([flag: "1"]))
  }

  func testTheFlagOutsideTheTemporaryFolderNeverExportsVectors() {
    let home = "/Users/someone/Library/Application Support/Dict Local AI"
    XCTAssertFalse(allowed([flag: "1", "DICT_DATA_DIR": home]))
    XCTAssertFalse(allowed([flag: "1", "DICT_DATA_DIR": temporary.path]))
    let escape = temporary.appendingPathComponent("../elsewhere").path
    XCTAssertFalse(allowed([flag: "1", "DICT_DATA_DIR": escape]))
  }

  func testOnlyTheExactFlagValueInsideTheTemporaryFolderExportsVectors() {
    let data = temporary.appendingPathComponent("dict-ui-x/data").path
    XCTAssertTrue(allowed([flag: "1", "DICT_DATA_DIR": data]))
    XCTAssertFalse(allowed([flag: "true", "DICT_DATA_DIR": data]))
  }
}
