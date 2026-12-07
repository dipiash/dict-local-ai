import XCTest

@testable import DictLocalAI

@MainActor
final class VadProbabilityCommandTests: IsolatedTestCase {
  private let flag = VadProbabilityArguments.flag
  private let required = ["a.wav", "--vad-model", "/m", "--report-json", "o.json"]

  func testNormalLaunchAndOtherCommandsBypassTheCommand() {
    XCTAssertNil(VadProbabilityArguments.parse([]))
    XCTAssertNil(VadProbabilityArguments.parse(["--recognize-audio", "a.wav"]))
  }

  func testHelpIsAccepted() {
    XCTAssertEqual(VadProbabilityArguments.parse([flag, "--help"]), .help)
  }

  func testDefaultsAreCpuOnlyWholeFileAndFinalStateOnly() {
    XCTAssertEqual(
      VadProbabilityArguments.parse([flag] + required),
      .run(VadProbabilityOptions(input: "a.wav", modelDirectory: "/m", output: "o.json")))
  }

  func testOptionsAreReadInAnyOrder() {
    let command = VadProbabilityArguments.parse(
      [flag, "--state-every", "31", "--compute-units", "all", "--chunk-samples", "1000"] + required)
    var expected = VadProbabilityOptions(input: "a.wav", modelDirectory: "/m", output: "o.json")
    expected.computeUnits = "all"
    expected.chunkSamples = 1000
    expected.stateEvery = 31
    XCTAssertEqual(command, .run(expected))
  }

  func testRefusesBadArguments() {
    let bad: [[String]] = [
      [flag],
      [flag, "--vad-model", "/m", "--report-json", "o.json"],
      [flag, "a.wav", "--report-json", "o.json"],
      [flag, "a.wav", "--vad-model", "/m"],
      [flag, "a.wav", "b.wav", "--vad-model", "/m", "--report-json", "o.json"],
      [flag] + required + ["--compute-units", "gpu"],
      [flag] + required + ["--chunk-samples", "-5"],
      [flag] + required + ["--state-every", "many"],
      [flag] + required + ["--state-every"],
      [flag] + required + ["--extra"],
    ]
    for arguments in bad {
      guard case .invalid = VadProbabilityArguments.parse(arguments) else {
        return XCTFail("Expected invalid for \(arguments)")
      }
    }
  }

  func testReportPathMustStayUnderTheCacheRootWithoutSymlinks() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("vad-root-\(UUID().uuidString)")
    let outside = manager.temporaryDirectory.appendingPathComponent("vad-out-\(UUID().uuidString)")
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    try manager.createDirectory(at: outside, withIntermediateDirectories: true)
    defer {
      try? manager.removeItem(at: root)
      try? manager.removeItem(at: outside)
    }
    try manager.createSymbolicLink(
      at: root.appendingPathComponent("link"), withDestinationURL: outside)
    XCTAssertNil(VadOutputPath.problem(root.appendingPathComponent("a/b.json").path, root: root))
    XCTAssertNotNil(
      VadOutputPath.problem(outside.appendingPathComponent("b.json").path, root: root))
    XCTAssertNotNil(
      VadOutputPath.problem(root.appendingPathComponent("../escape.json").path, root: root))
    XCTAssertNotNil(VadOutputPath.problem(root.path, root: root))
    XCTAssertNotNil(
      VadOutputPath.problem(root.appendingPathComponent("link/b.json").path, root: root))
    XCTAssertNotNil(VadOutputPath.problem("/x.json", root: root.appendingPathComponent("missing")))
  }
}
