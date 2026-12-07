import DictCore
import XCTest

@testable import DictLocalAI

final class TestIsolationTests: IsolatedTestCase {
  private let live = URL(
    fileURLWithPath: "/Users/someone/Library/Application Support/Dict Local AI")

  private func temporaryFolder() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-iso-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return root
  }

  func testTheLiveFolderAndItsSubfoldersAreRefused() {
    func problem(_ path: String?) -> String? {
      TestBootstrap.problem("DICT_DATA_DIR", path: path, live: live)
    }
    XCTAssertNotNil(problem(live.path))
    XCTAssertNotNil(problem(live.appendingPathComponent("sub/deeper").path))
    XCTAssertNotNil(problem(live.path + "/"))
    XCTAssertNil(problem("/tmp/other"))
    XCTAssertNil(problem(live.path + "-copy"))
    XCTAssertNil(problem(nil))
    XCTAssertNil(problem(""))
  }

  func testSymlinksIntoTheLiveFolderAreRefused() throws {
    let root = try temporaryFolder()
    let real = root.appendingPathComponent("real", isDirectory: true)
    let sub = real.appendingPathComponent("sub", isDirectory: true)
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

    XCTAssertNotNil(TestBootstrap.problem("X", path: link.path, live: real))
    XCTAssertNotNil(
      TestBootstrap.problem("X", path: link.appendingPathComponent("sub").path, live: real))
  }

  func testRelativeSymlinkIntoAnUncreatedLiveFolderIsRefused() throws {
    let root = try temporaryFolder()
    let live = root.appendingPathComponent("uncreated", isDirectory: true)
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "uncreated")
    XCTAssertNotNil(TestBootstrap.problem("X", path: link.path, live: live))
  }

  func testTestRootInsideOrAtTheLiveFoldersIsRefusedBeforeAnythingIsCreated() throws {
    let root = try temporaryFolder()
    let liveData = root.appendingPathComponent("AppSupport/Dict Local AI", isDirectory: true)
    let liveLogs = root.appendingPathComponent("Logs/Dict Local AI", isDirectory: true)
    try FileManager.default.createDirectory(at: liveData, withIntermediateDirectories: true)
    let link = root.appendingPathComponent("link-to-live")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: liveData)

    func plan(_ testRoot: URL, _ environment: [String: String] = [:]) -> Result<Void, Error> {
      TestBootstrap.plan(
        root: testRoot, environment: environment, liveData: liveData, liveLogs: liveLogs,
        runID: "X"
      ).map { _ in () }.mapError { $0 }
    }
    for refused in [liveData, liveData.appendingPathComponent("deeper"), link, liveLogs] {
      XCTAssertThrowsError(try plan(refused).get(), refused.path)
    }
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: liveData.appendingPathComponent("dict-test-run-X").path))

    let fine = root.appendingPathComponent("tests", isDirectory: true)
    let planned = try TestBootstrap.plan(
      root: fine, environment: [:], liveData: liveData, liveLogs: liveLogs, runID: "X"
    ).get()
    XCTAssertEqual(planned.variables.map(\.name), ["DICT_DATA_DIR", "DICT_LOG_DIR"])
    XCTAssertTrue(
      planned.variables.allSatisfy { $0.path.hasPrefix(fine.path + "/dict-test-run-X/") })
    let keptOverride = try TestBootstrap.plan(
      root: fine, environment: ["DICT_DATA_DIR": fine.path, "DICT_LOG_DIR": fine.path],
      liveData: liveData, liveLogs: liveLogs, runID: "X"
    ).get()
    XCTAssertTrue(keptOverride.variables.isEmpty)
  }

  @MainActor
  func testEffectiveFoldersAreNotTheLiveOnes() throws {
    let environment = ProcessInfo.processInfo.environment
    let data = try XCTUnwrap(environment["DICT_DATA_DIR"], "The bootstrap must set DICT_DATA_DIR")
    let logs = try XCTUnwrap(environment["DICT_LOG_DIR"], "The bootstrap must set DICT_LOG_DIR")
    XCTAssertNil(TestBootstrap.problem("data", path: data, live: TestBootstrap.liveData))
    XCTAssertNil(TestBootstrap.problem("logs", path: logs, live: TestBootstrap.liveLogs))
    XCTAssertEqual(
      TestBootstrap.canonical(Paths.data), TestBootstrap.canonical(URL(fileURLWithPath: data)))
    let logURL = try XCTUnwrap(DiagnosticLog.shared.activeLogURL)
    XCTAssertEqual(
      TestBootstrap.canonical(logURL.deletingLastPathComponent()),
      TestBootstrap.canonical(URL(fileURLWithPath: logs)))
    XCTAssertTrue(PreferencesFactory.make() is JSONPreferences)
  }

  private func runChild(settingUp environment: (inout [String: String]) throws -> Void) throws
    -> Process
  {
    let child = try ChildTest.process(
      filter: "TestIsolationTests/testEffectiveFoldersAreNotTheLiveOnes")
    var values = ProcessInfo.processInfo.environment
    try environment(&values)
    child.environment = values
    try child.run()
    XCTAssertTrue(ChildTest.wait(child, timeout: 180), "The child did not finish")
    return child
  }

  func testBareChildWithoutOverridesGetsItsOwnTemporaryFolders() throws {
    let child = try runChild { values in
      values.removeValue(forKey: "DICT_DATA_DIR")
      values.removeValue(forKey: "DICT_LOG_DIR")
    }
    XCTAssertEqual(child.terminationStatus, 0)
  }

  func testChildWithOverridesIntoTheLiveFoldersStopsBeforeOpeningAnything() throws {
    let root = try temporaryFolder()
    let dataLink = root.appendingPathComponent("data-link")
    let logLink = root.appendingPathComponent("log-link")
    try FileManager.default.createSymbolicLink(
      at: dataLink, withDestinationURL: TestBootstrap.liveData)
    try FileManager.default.createSymbolicLink(
      at: logLink, withDestinationURL: TestBootstrap.liveLogs)

    let viaSymlink = try runChild { values in
      values["DICT_DATA_DIR"] = dataLink.path
      values["DICT_LOG_DIR"] = logLink.path
    }
    XCTAssertNotEqual(viaSymlink.terminationStatus, 0)
    XCTAssertEqual(viaSymlink.terminationReason, .uncaughtSignal)

    let subfolder = try runChild { values in
      values["DICT_DATA_DIR"] = TestBootstrap.liveData.appendingPathComponent("x").path
      values["DICT_LOG_DIR"] = root.path
    }
    XCTAssertEqual(subfolder.terminationReason, .uncaughtSignal)
  }
}
