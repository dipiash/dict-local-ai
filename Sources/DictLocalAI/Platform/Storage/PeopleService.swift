import DictCore
import DictStorage
import Foundation
import Synchronization

struct PersonEntry: Equatable, Sendable {
  let person: PersonRecord
  let samples: [VoiceSampleRecord]
}

protocol PeopleServing: Sendable {
  func load() throws -> [PersonEntry]
  func create(name: String, isSelf: Bool) throws
  func rename(_ id: UUID, to name: String) throws
  func setEnabled(_ id: UUID, _ enabled: Bool) throws
  func linkedRecordings(of id: UUID) throws -> Int
  func delete(_ id: UUID, removeNames: Bool, expectedRecordings: Int) throws
  func mergeConflicts(source: UUID, target: UUID) throws -> Int
  func merge(source: UUID, into target: UUID, expectedConflicts: Int) throws
  func revokeSample(_ id: UUID) throws
}

final class PeopleService: PeopleServing, @unchecked Sendable {
  private let directory: URL
  private let history: @Sendable () throws -> RecordingStore
  private let keyProvider: any VoiceKeyProvider
  private let sealer: any VoiceSampleSealer
  private let onEvent: @Sendable (String, String) -> Void
  private let lock = NSLock()
  private var cached: VoiceDataCoordinator?
  let automaticNaming = Mutex(false)
  var autoMode: AutoMode { automaticNaming.withLock { $0 } ? .applied : .suggested }

  init(
    directory: URL, history: @escaping @Sendable () throws -> RecordingStore,
    keyProvider: any VoiceKeyProvider, sealer: any VoiceSampleSealer,
    onEvent: @escaping @Sendable (String, String) -> Void = { _, _ in }
  ) {
    self.directory = directory
    self.history = history
    self.keyProvider = keyProvider
    self.sealer = sealer
    self.onEvent = onEvent
  }

  static func live() -> PeopleService {
    PeopleService(
      directory: PeopleDirectory.url(dataDirectory: Paths.data),
      history: { try RecordingDatabase.require() },
      keyProvider: LoginKeychainVoiceKeyProvider(
        service: VoiceKeyScope.service(
          dataDirectory: Paths.data, productionDirectory: Paths.root)),
      sealer: AESGCMVoiceSampleSealer(),
      onEvent: { DiagnosticLog.shared.event("people-db", $0, $1) })
  }

  private func coordinator() throws -> VoiceDataCoordinator {
    lock.lock()
    defer { lock.unlock() }
    if let cached { return cached }
    let made = VoiceDataCoordinator(
      directory: directory, history: try history(), keyProvider: keyProvider, sealer: sealer,
      onEvent: onEvent)
    cached = made
    return made
  }

  func load() throws -> [PersonEntry] {
    let coordinator = try coordinator()
    if try !history().unfinishedPurges().isEmpty { try coordinator.resumePendingPurges() }
    guard let store = try coordinator.existingPeople() else { return [] }
    return try store.people().map { PersonEntry(person: $0, samples: try store.samples(of: $0.id)) }
  }

  func create(name: String, isSelf: Bool) throws {
    try coordinator().people().createPerson(name: name, isSelf: isSelf)
  }

  private func existing() throws -> PeopleStore {
    guard let store = try coordinator().existingPeople() else { throw PeopleStoreError.notFound }
    return store
  }

  func rename(_ id: UUID, to name: String) throws {
    try existing().rename(id, to: name)
  }

  func setEnabled(_ id: UUID, _ enabled: Bool) throws {
    try existing().setEnabled(id, enabled)
  }

  func linkedRecordings(of id: UUID) throws -> Int {
    try history().recordingsLinked(to: id)
  }

  func delete(_ id: UUID, removeNames: Bool, expectedRecordings: Int) throws {
    try coordinator().deletePerson(
      id, removeNames: removeNames, expectedRecordings: expectedRecordings)
  }

  func mergeConflicts(source: UUID, target: UUID) throws -> Int {
    try history().mergeContradictions(source: source, target: target)
  }

  func merge(source: UUID, into target: UUID, expectedConflicts: Int) throws {
    try coordinator().mergePeople(
      source: source, into: target, expectedConflicts: expectedConflicts)
  }

  func revokeSample(_ id: UUID) throws {
    try coordinator().revokeSample(id)
  }
}

protocol VoiceSampleSaving: Sendable {
  func save(
    _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
    source: SampleSource
  ) throws
}

extension PeopleService: VoiceSampleSaving {
  func save(
    _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
    source: SampleSource
  ) throws {
    let store = try coordinator().people()
    try store.registerModel(
      EmbeddingModelRecord(
        modelID: VoiceProfileModel.id, family: "wespeaker-resnet34-lm",
        revision: VoiceProfileModel.revision, weightsSHA256: VoiceProfileModel.weightsSHA256,
        dimension: VoiceProfileModel.dimension, frontendHash: "fluidaudio-embedding-extractor",
        runtime: "coreml"))
    try store.addSample(
      person: person, accepted: accepted, source: source,
      consent: ConsentStatement(
        statementVersion: "enroll-1", locale: locale,
        subject: isSelf ? .selfPerson : .otherAttested,
        scope: "recognize_on_this_mac"))
  }
}
