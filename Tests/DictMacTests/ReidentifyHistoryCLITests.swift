import Foundation
import XCTest

@testable import DictLocalAI

final class ReidentifyHistoryCLITests: IsolatedTestCase {
  private let fileManager = FileManager.default

  private func sandbox() throws -> (root: URL, outside: URL) {
    let sandbox = fileManager.temporaryDirectory.appendingPathComponent(
      "dict-reidentify-\(UUID().uuidString)", isDirectory: true
    ).resolvingSymlinksInPath()
    let root = sandbox.appendingPathComponent("root", isDirectory: true)
    let outside = sandbox.appendingPathComponent("outside", isDirectory: true)
    for folder in [root, outside] {
      try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    addTeardownBlock { try? FileManager.default.removeItem(at: sandbox) }
    return (root, outside)
  }

  private func accepted(data: URL, logs: URL?, root: URL) -> Bool {
    var environment = ["DICT_DATA_DIR": data.path]
    if let logs { environment["DICT_LOG_DIR"] = logs.path }
    return ReidentifyHistoryArguments.isTestDataFolder(
      environment: environment, temporaryDirectory: root)
  }

  private func folder(_ name: String, in root: URL) throws -> URL {
    let url = root.appendingPathComponent(name, isDirectory: true)
    try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  func testTwoFoldersInsideTheTemporaryFolderAreAccepted() throws {
    let (root, _) = try sandbox()
    XCTAssertTrue(
      accepted(data: try folder("data", in: root), logs: try folder("logs", in: root), root: root))
  }

  func testWithoutALogFolderTheRunIsRefusedSoNoRealLogIsWritten() throws {
    let (root, _) = try sandbox()
    XCTAssertFalse(accepted(data: try folder("data", in: root), logs: nil, root: root))
  }

  func testALogFolderOutsideTheTemporaryFolderIsRefused() throws {
    let (root, outside) = try sandbox()
    XCTAssertFalse(accepted(data: try folder("data", in: root), logs: outside, root: root))
  }

  func testALinkedDatabaseThatLeadsOutIsRefusedAndTheMarkerStaysAsItWas() throws {
    let (root, outside) = try sandbox()
    let marker = outside.appendingPathComponent("recordings.sqlite3")
    let content = Data("marker database".utf8)
    try content.write(to: marker)
    let data = try folder("data", in: root)
    try fileManager.createSymbolicLink(
      at: data.appendingPathComponent("recordings.sqlite3"), withDestinationURL: marker)
    XCTAssertFalse(accepted(data: data, logs: try folder("logs", in: root), root: root))
    XCTAssertEqual(try Data(contentsOf: marker), content)
    XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: outside.path).count, 1)
  }

  func testADataFolderThatIsALinkOutIsRefused() throws {
    let (root, outside) = try sandbox()
    let data = root.appendingPathComponent("data", isDirectory: true)
    try fileManager.createSymbolicLink(at: data, withDestinationURL: outside)
    XCTAssertFalse(accepted(data: data, logs: try folder("logs", in: root), root: root))
  }

  func testALinkInsideTheAudioFolderIsRefused() throws {
    let (root, outside) = try sandbox()
    let data = try folder("data", in: root)
    let audio = try folder("Audio", in: data)
    try fileManager.createSymbolicLink(
      at: audio.appendingPathComponent("a.wav"), withDestinationURL: outside)
    XCTAssertFalse(accepted(data: data, logs: try folder("logs", in: root), root: root))
  }
}

final class ReidentifyHistoryModeTests: IsolatedTestCase {
  @MainActor
  func testTheCommandReadsTheModeFromTheSettingsStorageOfTheDataFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let environment = ["DICT_DATA_DIR": folder.path]
    XCTAssertFalse(ReidentifyHistoryRunner.automaticNaming(environment: environment))
    JSONPreferences(directory: folder).nameSpeakersAutomatically = true
    XCTAssertTrue(ReidentifyHistoryRunner.automaticNaming(environment: environment))
  }
}
