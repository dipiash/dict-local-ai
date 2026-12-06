import CSQLite
import Foundation
import XCTest

@testable import DictLocalAI
@testable import DictStorage

final class VoiceStorageAdapterTests: IsolatedTestCase {
  private let model = EmbeddingModelRecord(
    modelID: "test-model", family: "test", revision: "r", weightsSHA256: "abc", dimension: 4,
    frontendHash: "f", runtime: "test")
  private let consent = ConsentStatement(
    statementVersion: "1", locale: "en", subject: .otherAttested, scope: "this Mac")
  private let vector: [Float] = [0.5, -1.25, 3.0, 0.0625]

  private struct Setup {
    let folder: URL
    let keys: InMemoryVoiceKeyProvider
    let store: PeopleStore
    let alice: PersonRecord
    let bob: PersonRecord
    let one: VoiceSampleRecord
    let two: VoiceSampleRecord
  }

  private func setup() throws -> Setup {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-voice-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let keys = InMemoryVoiceKeyProvider()
    let store = try PeopleStore(
      directory: folder, keyProvider: keys, sealer: AESGCMVoiceSampleSealer())
    try store.registerModel(model)
    var other = model
    other.modelID = "other-model"
    try store.registerModel(other)
    let alice = try store.createPerson(name: "Alice")
    let bob = try store.createPerson(name: "Bob")
    let one = try store.addSample(
      person: alice.id, modelID: model.modelID, vector: vector, netSpeechSeconds: 9,
      source: .microphone, consent: consent)
    let two = try store.addSample(
      person: alice.id, modelID: model.modelID, vector: [1, 2, 3, 4], netSpeechSeconds: 9,
      source: .microphone, consent: consent)
    keys.alias("voice-key-2", of: PeopleStore.currentKeyID)
    return Setup(
      folder: folder, keys: keys, store: store, alice: alice, bob: bob, one: one, two: two)
  }

  private func execute(_ folder: URL, _ sql: String) {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    sqlite3_open(folder.appendingPathComponent("people.sqlite3").path, &db)
    sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil)
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
  }

  func testAESGCMRoundTripKeepsTheVectorOutOfTheFile() throws {
    let s = try setup()
    XCTAssertEqual(try s.store.vector(of: s.one.id), vector)
    XCTAssertEqual(try s.store.vector(of: s.two.id), [1, 2, 3, 4])
    try s.store.checkpoint()
    let raw = try Data(contentsOf: s.folder.appendingPathComponent("people.sqlite3"))
    let plain = Data(
      vector.flatMap { value in withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) } })
    XCTAssertNil(raw.range(of: plain), "The vector is stored in the clear")
  }

  func testEveryFieldBoundByTheAADBreaksAuthentication() throws {
    let cases: [(String, (Setup) -> String)] = [
      (
        "person",
        {
          "UPDATE voice_samples SET person_id='\($0.bob.id.uuidString)' WHERE id='\($0.one.id.uuidString)'"
        }
      ),
      (
        "model",
        { "UPDATE voice_samples SET model_id='other-model' WHERE id='\($0.one.id.uuidString)'" }
      ),
      ("dim", { "UPDATE voice_samples SET dim=8 WHERE id='\($0.one.id.uuidString)'" }),
      (
        "key id",
        { "UPDATE voice_samples SET key_id='voice-key-2' WHERE id='\($0.one.id.uuidString)'" }
      ),
      (
        "sample id",
        {
          """
          UPDATE voice_samples SET ciphertext=(SELECT ciphertext FROM voice_samples WHERE id='\($0.two.id.uuidString)'),
          nonce=(SELECT nonce FROM voice_samples WHERE id='\($0.two.id.uuidString)') WHERE id='\($0.one.id.uuidString)'
          """
        }
      ),
      (
        "tag",
        {
          "UPDATE voice_samples SET ciphertext=substr(ciphertext,1,19)||x'00' WHERE id='\($0.one.id.uuidString)'"
        }
      ),
    ]
    for (label, sql) in cases {
      let s = try setup()
      XCTAssertEqual(try s.store.vector(of: s.one.id), vector, "Control: \(label)")
      execute(s.folder, sql(s))
      XCTAssertThrowsError(try s.store.vector(of: s.one.id), label) {
        XCTAssertEqual($0 as? PeopleStoreError, .decryptionFailed, label)
      }
    }
  }

  func testAKeyOfTheWrongSizeIsRefusedBeforeAnyWrite() throws {
    XCTAssertThrowsError(
      try AESGCMVoiceSampleSealer().seal(Data([1]), key: Data(count: 16), aad: Data()))
  }

  func testPeopleFolderAndKeyFollowTheIsolatedDataFolder() {
    let isolated = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let data = Paths.data(environment: ["DICT_DATA_DIR": isolated.path])
    let people = PeopleDirectory.url(dataDirectory: data)
    XCTAssertEqual(people.path, isolated.standardizedFileURL.path + "/People")
    XCTAssertFalse(
      people.path.hasPrefix(TestBootstrap.liveData.path), "The live folder was reached")
    XCTAssertNotEqual(
      VoiceKeyScope.service(dataDirectory: data, productionDirectory: Paths.root),
      VoiceKeyScope.productionService)
    XCTAssertEqual(
      VoiceKeyScope.service(
        dataDirectory: Paths.data(environment: [:]), productionDirectory: Paths.root),
      VoiceKeyScope.productionService)
  }

  func testThisTestRunNeverSeesTheLivePeopleFolderOrKey() {
    let people = PeopleDirectory.url(dataDirectory: Paths.data)
    XCTAssertFalse(
      TestBootstrap.canonical(people).hasPrefix(TestBootstrap.canonical(TestBootstrap.liveData)),
      "\(people.path) is inside the installed app's folder")
    XCTAssertNotEqual(
      VoiceKeyScope.service(dataDirectory: Paths.data, productionDirectory: Paths.root),
      VoiceKeyScope.productionService)
  }
}
