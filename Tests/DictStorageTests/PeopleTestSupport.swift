import Foundation

#if os(macOS)
  import CSQLite
  import DictCore
  import XCTest

  @testable import DictStorage

  final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ name: String, _ details: String) {
      lock.withLock { values.append("\(name) \(details)") }
    }
    var all: [String] { lock.withLock { values } }
  }

  struct TestSealer: VoiceSampleSealer {
    private func tag(_ key: Data, _ nonce: Data, _ aad: Data, _ plain: Data) -> Data {
      var state: UInt64 = 0xcbf2_9ce4_8422_2325
      for part in [key, nonce, aad, plain] {
        for byte in part + Data([0xFF]) {
          state ^= UInt64(byte)
          state = state &* 0x0000_0100_0000_01B3
        }
      }
      return Data(
        (0..<16).map { UInt8(truncatingIfNeeded: state >> UInt64(($0 % 8) * 8)) &+ UInt8($0) })
    }

    private func mask(_ data: Data, _ key: Data) -> Data {
      Data(data.enumerated().map { $0.element ^ key[$0.offset % key.count] })
    }

    func seal(_ plaintext: Data, key: Data, aad: Data) throws -> (nonce: Data, ciphertext: Data) {
      let nonce = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
      return (nonce, mask(plaintext, key) + tag(key, nonce, aad, plaintext))
    }

    func open(nonce: Data, ciphertext: Data, key: Data, aad: Data) throws -> Data {
      guard ciphertext.count >= 16 else { throw PeopleStoreError.decryptionFailed }
      let plain = mask(ciphertext.dropLast(16), key)
      guard Data(ciphertext.suffix(16)) == tag(key, nonce, aad, plain) else {
        throw PeopleStoreError.decryptionFailed
      }
      return plain
    }
  }

  final class PeopleFixture: @unchecked Sendable {
    let root: URL
    let keys = InMemoryVoiceKeyProvider()
    let events = EventLog()
    let journalMode: PeopleJournalMode
    var history: RecordingStore
    var coordinator: VoiceDataCoordinator

    var peopleDirectory: URL { root.appendingPathComponent("People", isDirectory: true) }
    var historyURL: URL { root.appendingPathComponent("recordings.sqlite3") }

    static let model = EmbeddingModelRecord(
      modelID: "test-model-a", family: "test", revision: "r1",
      weightsSHA256: String(repeating: "a", count: 64), dimension: 4, frontendHash: "fh1",
      runtime: "test")
    static let consent = ConsentStatement(
      statementVersion: "1", locale: "en", subject: .otherAttested, scope: "recognize on this Mac")

    init(journalMode: PeopleJournalMode = .wal, busyTimeoutMillis: Int = 5_000) throws {
      self.journalMode = journalMode
      root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "dict-people-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let log = events
      history = try RecordingStore(url: root.appendingPathComponent("recordings.sqlite3")) {
        log.add($0, $1)
      }
      coordinator = VoiceDataCoordinator(
        directory: root.appendingPathComponent("People", isDirectory: true), history: history,
        keyProvider: keys, sealer: TestSealer(), journalMode: journalMode,
        busyTimeoutMillis: busyTimeoutMillis
      ) { log.add($0, $1) }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func restart(busyTimeoutMillis: Int = 5_000) throws {
      coordinator.closePeople()
      let log = events
      history = try RecordingStore(url: historyURL) { log.add($0, $1) }
      coordinator = VoiceDataCoordinator(
        directory: peopleDirectory, history: history, keyProvider: keys, sealer: TestSealer(),
        journalMode: journalMode,
        busyTimeoutMillis: busyTimeoutMillis
      ) { log.add($0, $1) }
    }

    func people() throws -> PeopleStore {
      let store = try coordinator.people()
      try store.registerModel(Self.model)
      return store
    }

    func addSample(_ person: UUID, vector: [Float] = [0.1, 0.2, 0.3, 0.4]) throws
      -> VoiceSampleRecord
    {
      try people().addSample(
        person: person, modelID: Self.model.modelID, vector: vector, netSpeechSeconds: 9,
        source: .microphone, consent: Self.consent)
    }

    func recording(names: [String: String] = [:]) throws -> (id: UUID, layout: String) {
      var document = FileTranscript(source: "Meeting", duration: 4)
      document.segments = [
        TranscriptSegment(start: 0, end: 1, text: "Hello there", speakerID: "1"),
        TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
        TranscriptSegment(start: 2, end: 3, text: "How are you", speakerID: "1"),
      ]
      document.speakerNames = names
      let id = try history.create(document, category: .meeting)
      return (id, try XCTUnwrap(try history.layoutHash(for: id)))
    }
  }

  func hasEvent(_ log: EventLog, _ prefix: String) -> Bool {
    log.all.contains { $0.hasPrefix(prefix) }
  }
#endif
