import DictStorage
import Foundation
import XCTest

@testable import DictLocalAI

final class LoginKeychainVoiceKeyProviderTests: IsolatedTestCase {
  private typealias Provider = LoginKeychainVoiceKeyProvider
  private let key = Data(repeating: 7, count: 32)

  private typealias Tool = SecurityToolKeychain

  private func outcome(_ code: Int32, output: String = "", error: String = "") -> Tool.Outcome {
    .init(exitCode: code, output: output, error: error)
  }

  func testToolExitCodesMapToStatuses() {
    XCTAssertEqual(Tool.status(outcome(0)), .ok)
    XCTAssertEqual(
      Tool.status(outcome(44, error: "The specified item could not be found in the keychain.")),
      .notFound)
    XCTAssertEqual(Tool.status(outcome(44, error: "something else")), .unavailable)
    XCTAssertEqual(Tool.status(outcome(45)), .duplicate)
    XCTAssertEqual(Tool.status(outcome(51)), .denied)
    XCTAssertEqual(Tool.status(outcome(128)), .denied)
    XCTAssertEqual(Tool.status(outcome(36)), .unavailable)
    XCTAssertEqual(Tool.status(nil), .unavailable)
  }

  func testLookupMapsToTheThreeStates() {
    let text = Provider.hex(key)
    XCTAssertEqual(Provider.lookup(status: .ok, secret: text), .found(key))
    XCTAssertEqual(Provider.lookup(status: .notFound, secret: nil), .absent)
    XCTAssertEqual(Provider.lookup(status: .denied, secret: nil), .denied)
    XCTAssertEqual(Provider.lookup(status: .unavailable, secret: nil), .unavailable)
  }

  func testMalformedRecordNeverLooksLikeAKeyOrAbsent() {
    XCTAssertEqual(Provider.lookup(status: .ok, secret: nil), .unavailable)
    XCTAssertEqual(Provider.lookup(status: .ok, secret: "abc"), .unavailable)
    let notHex = String(repeating: "zz", count: 32)
    XCTAssertEqual(Provider.lookup(status: .ok, secret: notHex), .unavailable)
  }

  func testWriteStatusMapsToErrors() {
    XCTAssertEqual(Provider.error(status: .duplicate), .alreadyExists)
    XCTAssertEqual(Provider.error(status: .denied), .denied)
    XCTAssertEqual(Provider.error(status: .unavailable), .unavailable)
  }

  func testHexRoundTrip() {
    XCTAssertEqual(Provider.decode(Provider.hex(key)), key)
    XCTAssertEqual(Provider.hex(Data([0, 255, 16])), "00ff10")
  }

  private func fakeKeychain(
    _ run: @escaping Tool.Run
  ) throws -> Tool {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data("kych".utf8)))
    addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
    return Tool(keychainPath: path, run: run)
  }

  func testCreateSendsTheKeyOnlyThroughStdinAndNamesTheKeychainFile() throws {
    let seen = LockedBox<(args: [String], stdin: String?)>()
    let tool = try fakeKeychain { args, stdin in
      seen.value = (args, stdin)
      return Tool.Outcome(exitCode: 0, output: "", error: "")
    }
    let created = try Provider(service: "svc", keychain: tool).create(keyID: "id")
    let call = try XCTUnwrap(seen.value)
    XCTAssertEqual(call.args, ["-i"])
    let line = try XCTUnwrap(call.stdin)
    XCTAssertTrue(line.contains(Provider.hex(created)))
    XCTAssertTrue(line.contains("-T /usr/bin/security"))
    XCTAssertTrue(line.contains(tool.keychainPath))
    XCTAssertFalse(call.args.joined().contains(Provider.hex(created)))
  }

  func testCreateRefusesNamesThatCouldBreakTheCommandLine() throws {
    let called = LockedBox<Bool>()
    let tool = try fakeKeychain { _, _ in
      called.value = true
      return Tool.Outcome(exitCode: 0, output: "", error: "")
    }
    XCTAssertThrowsError(try Provider(service: "a\" b", keychain: tool).create(keyID: "id")) {
      XCTAssertEqual($0 as? VoiceKeyError, .unavailable)
    }
    XCTAssertNil(called.value)
  }

  func testLookupAsksForTheValueWithoutAnyInput() throws {
    let seen = LockedBox<(args: [String], stdin: String?)>()
    let answer = Provider.hex(key) + "\n"
    let tool = try fakeKeychain { args, stdin in
      seen.value = (args, stdin)
      return Tool.Outcome(exitCode: 0, output: answer, error: "")
    }
    XCTAssertEqual(Provider(service: "svc", keychain: tool).lookup(keyID: "id"), .found(key))
    XCTAssertEqual(seen.value?.args.first, "find-generic-password")
    XCTAssertNil(seen.value?.stdin)
  }

  func testMissingKeychainFileIsUnavailableNotAbsent() {
    let tool = Tool(keychainPath: "/nonexistent/login.keychain-db") { _, _ in
      XCTFail("security must not run")
      return nil
    }
    XCTAssertEqual(Provider(service: "svc", keychain: tool).lookup(keyID: "id"), .unavailable)
  }

  func testForeignFileIsUnavailableNotAbsent() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    let hosts = Data("127.0.0.1 localhost".utf8)
    XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: hosts))
    addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
    let tool = Tool(keychainPath: path) { _, _ in
      XCTFail("security must not run")
      return nil
    }
    let provider = Provider(service: "svc", keychain: tool)
    XCTAssertEqual(provider.lookup(keyID: "id"), .unavailable)
    XCTAssertThrowsError(try provider.create(keyID: "id")) {
      XCTAssertEqual($0 as? VoiceKeyError, .unavailable)
    }
  }

  func testDeleteTreatsAMissingRecordAsDone() throws {
    let tool = try fakeKeychain { _, _ in
      Tool.Outcome(
        exitCode: 44, output: "", error: "The specified item could not be found in the keychain.")
    }
    XCTAssertNoThrow(try Provider(service: "svc", keychain: tool).delete(keyID: "id"))
  }

  func testIsolatedDataFolderUsesItsOwnService() {
    let production = URL(fileURLWithPath: "/tmp/dict-production", isDirectory: true)
    let other = URL(fileURLWithPath: "/tmp/dict-other", isDirectory: true)
    XCTAssertEqual(
      VoiceKeyScope.service(dataDirectory: production, productionDirectory: production),
      VoiceKeyScope.productionService)
    XCTAssertNotEqual(
      VoiceKeyScope.service(dataDirectory: other, productionDirectory: production),
      VoiceKeyScope.productionService)
  }

  func testLiveKeychainCreateReadDeleteAndAbsentAgain() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["DICT_LIVE_KEYCHAIN_TEST"] == "1",
      "Set DICT_LIVE_KEYCHAIN_TEST=1 to use the real login Keychain.")
    let provider = Provider(service: "Dict Local AI voice key live test \(UUID().uuidString)")
    let id = "live-test-key"
    addTeardownBlock { try? provider.delete(keyID: id) }
    XCTAssertEqual(provider.lookup(keyID: id), .absent)
    let created = try provider.create(keyID: id)
    XCTAssertEqual(created.count, 32)
    XCTAssertEqual(provider.lookup(keyID: id), .found(created))
    let found = try securityFind(provider.service, id)
    XCTAssertEqual(found, 0, "The record is in the login Keychain file")
    XCTAssertThrowsError(try provider.create(keyID: id)) {
      XCTAssertEqual($0 as? VoiceKeyError, .alreadyExists)
    }
    XCTAssertEqual(provider.lookup(keyID: id), .found(created), "A second create keeps the key")
    try provider.delete(keyID: id)
    XCTAssertEqual(provider.lookup(keyID: id), .absent)
  }

  private func securityFind(_ service: String, _ account: String) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    process.arguments = [
      "find-generic-password", "-s", service, "-a", account,
      NSHomeDirectory() + "/Library/Keychains/login.keychain-db",
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }
}

private final class LockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value?
  var value: Value? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return stored
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      stored = newValue
    }
  }
}
