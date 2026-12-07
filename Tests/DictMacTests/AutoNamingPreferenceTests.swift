import XCTest

@testable import DictLocalAI

final class AutoNamingPreferenceTests: IsolatedTestCase {
  @MainActor
  func testNamingSpeakersAutomaticallyIsOffByDefaultAndPersistsInBothStorages() throws {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let first = Preferences(storage: UserDefaultsPreferences(defaults: defaults))
    XCTAssertFalse(first.nameSpeakersAutomatically)
    first.nameSpeakersAutomatically = true
    XCTAssertTrue(
      Preferences(storage: UserDefaultsPreferences(defaults: defaults)).nameSpeakersAutomatically)
    defaults.removePersistentDomain(forName: suite)

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let json = Preferences(storage: JSONPreferences(directory: folder))
    XCTAssertFalse(json.nameSpeakersAutomatically)
    json.nameSpeakersAutomatically = true
    XCTAssertTrue(
      Preferences(storage: JSONPreferences(directory: folder)).nameSpeakersAutomatically)
  }
}
