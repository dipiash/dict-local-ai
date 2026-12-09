import DictCore
import Foundation
import XCTest

final class BoundedSessionLogTests: XCTestCase {
  func testRotationPreservesActivePathAndBoundsClosedSegments() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("session-20000101-000000-42.log")
    let writer = try BoundedSessionLog(url: url, maximumBytes: 4, maximumArchives: 2)
    for value in ["aaaa", "bbbb", "cccc", "dddd"] {
      try writer.append(Data(value.utf8))
    }
    XCTAssertEqual(writer.activeURL, url)
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "dddd")
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    XCTAssertEqual(
      names,
      [
        "session-20000101-000000-42-r000002.log",
        "session-20000101-000000-42-r000003.log",
        "session-20000101-000000-42.log",
      ])
    XCTAssertEqual(
      try String(contentsOf: folder.appendingPathComponent(names[0]), encoding: .utf8), "bbbb")
    XCTAssertEqual(
      try String(contentsOf: folder.appendingPathComponent(names[1]), encoding: .utf8), "cccc")
    XCTAssertThrowsError(try writer.append(Data("oversized".utf8)))
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "dddd")
  }

  func testOpeningExistingFileOrSymlinkDoesNotOverwrite() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = folder.appendingPathComponent("original.log")
    try Data("keep".utf8).write(to: original)
    let link = folder.appendingPathComponent("link.log")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
    XCTAssertThrowsError(try BoundedSessionLog(url: original))
    XCTAssertThrowsError(try BoundedSessionLog(url: link))
    XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "keep")
  }

  func testArchiveNameCollisionLeavesActiveLogUntouched() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("session-20000101-000000-42.log")
    let writer = try BoundedSessionLog(url: url, maximumBytes: 4, maximumArchives: 1)
    try writer.append(Data("aaaa".utf8))
    let collision = folder.appendingPathComponent("session-20000101-000000-42-r000001.log")
    try Data("keep".utf8).write(to: collision)
    XCTAssertThrowsError(try writer.append(Data("bbbb".utf8)))
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "aaaa")
    XCTAssertEqual(try String(contentsOf: collision, encoding: .utf8), "keep")
  }
}
