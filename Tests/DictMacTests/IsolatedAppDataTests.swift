import DictApplication
import XCTest

@testable import DictLocalAI

final class IsolatedAppDataTests: IsolatedTestCase {
  private func folder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  func testWithoutOverrideDataRemainsInApplicationSupport() {
    XCTAssertEqual(Paths.data(environment: [:]), Paths.root)
    XCTAssertEqual(Paths.data(environment: ["DICT_DATA_DIR": ""]), Paths.root)
  }

  func testModelFoldersFollowTheDataFolder() {
    let dir = folder()
    let environment = ["DICT_DATA_DIR": dir.path]
    let base = dir.standardizedFileURL.path
    XCTAssertEqual(Paths.data(environment: environment).path, base)
    for kind in [ManagedModel.ultra, .nemotron, .voice] {
      XCTAssertEqual(
        HuggingFaceModels.installationsRoot(kind, environment: environment).path,
        "\(base)/Models/Verified/\(kind.rawValue)")
      XCTAssertEqual(
        HuggingFaceModels.receiptURL(kind, environment: environment).path,
        "\(base)/Models/receipts/\(kind.rawValue).json")
    }
    XCTAssertEqual(
      HuggingFaceModels.installationsRoot(.voice, environment: [:]).path,
      Paths.root.appendingPathComponent("Models/Verified/voice").path)
  }

  func testVoiceModelsAreMissingWithoutAVerifiedReceipt() {
    XCTAssertNil(VoiceProfileModel.verifiedDirectory())
    XCTAssertThrowsError(try VoiceSampleAnalyzer.live()) {
      XCTAssertEqual($0 as? VoiceSampleError, .modelsMissing)
    }
  }

  @MainActor
  func testNormalLaunchKeepsUserDefaultsForPreferences() {
    XCTAssertTrue(PreferencesFactory.make(environment: [:]) is UserDefaultsPreferences)
  }

  @MainActor
  func testIsolatedPreferencesAreWrittenToOverrideDirectory() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let environment = ["DICT_DATA_DIR": dir.path]
    let first = PreferencesFactory.make(environment: environment)
    XCTAssertTrue(first.saveAudio)
    first.saveAudio = false
    first.enabled = false
    first.microphone = "Desk mic"
    first.hold = .toggle
    let second = PreferencesFactory.make(environment: environment)
    XCTAssertFalse(second.saveAudio)
    XCTAssertFalse(second.enabled)
    XCTAssertTrue(second.saveHistory)
    XCTAssertEqual(second.microphone, "Desk mic")
    XCTAssertEqual(second.hold, .toggle)
    let file = dir.appendingPathComponent("preferences.json")
    let text = try String(contentsOf: file, encoding: .utf8)
    XCTAssertTrue(text.contains("\"historyAudio\" : false"), text)
  }
}
