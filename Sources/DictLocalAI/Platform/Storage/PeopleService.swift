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

extension PeopleService: SpeakerLinking {
  func snapshot(recording: UUID) throws -> SpeakerLinkSnapshot? {
    guard let links = try history().linksSnapshot(for: recording) else { return nil }
    let store = try coordinator().existingPeople()
    let people = try store?.people() ?? []
    return SpeakerLinkSnapshot(
      recording: recording, layoutHash: links.layoutHash, assignments: links.rows,
      people: people.map { person in
        let samples = try? store?.samples(of: person.id)
        return PersonChoice(
          id: person.id, name: person.displayName, enabled: person.enabled,
          hasCurrentSample: samples?.contains { $0.modelID == VoiceProfileModel.id } ?? false,
          isSelf: person.isSelf)
      })
  }

  private func finishPendingDeletions() throws {
    if try !history().unfinishedPurges().isEmpty { try coordinator().resumePendingPurges() }
  }

  func assign(_ context: SpeakerLinkContext, slot: String, person: UUID) throws {
    try finishPendingDeletions()
    try coordinator().assignManual(
      recording: context.recording, slot: slot, person: person, layoutHash: context.layoutHash)
  }

  func reject(_ context: SpeakerLinkContext, slot: String, person: UUID) throws {
    try finishPendingDeletions()
    try coordinator().rejectCandidate(
      recording: context.recording, slot: slot, person: person, layoutHash: context.layoutHash)
  }

  func acceptSuggestion(_ context: SpeakerLinkContext, slot: String, person: UUID, runID: String)
    throws
  {
    try finishPendingDeletions()
    try coordinator().assignManual(
      recording: context.recording, slot: slot, person: person, layoutHash: context.layoutHash,
      suggestion: .init(runID: runID, modelID: VoiceProfileModel.id))
  }

  func rejectSuggestion(_ context: SpeakerLinkContext, slot: String, person: UUID, runID: String)
    throws
  {
    try finishPendingDeletions()
    try coordinator().rejectCandidate(
      recording: context.recording, slot: slot, person: person, layoutHash: context.layoutHash,
      suggestion: .init(runID: runID, modelID: VoiceProfileModel.id))
  }

  func reset(_ context: SpeakerLinkContext, slot: String) throws {
    try finishPendingDeletions()
    try history().resetSlot(
      recording: context.recording, slot: slot, layoutHash: context.layoutHash)
  }

  func createProfile(name: String, for context: SpeakerLinkContext, slot: String) throws
    -> PersonChoice
  {
    try finishPendingDeletions()
    let person = try coordinator().createPersonForSlot(
      name: name, recording: context.recording, slot: slot, layoutHash: context.layoutHash)
    return PersonChoice(
      id: person.id, name: person.displayName, enabled: person.enabled, isSelf: person.isSelf)
  }

  func confirmStale(
    _ context: SpeakerLinkContext, slot: String, expecting: Set<String>, names: [UUID: String]
  ) throws {
    try finishPendingDeletions()
    try coordinator().confirmStaleAssignments(
      recording: context.recording, slot: slot, layoutHash: context.layoutHash,
      expecting: expecting, names: names)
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

enum HistorySampleError: Error, Equatable {
  case ownVoiceNeedsMicrophone
  case assignmentChanged
}

protocol HistorySampleSaving: Sendable {
  func saveHistorySample(
    _ accepted: VoiceEnrollmentGate.Accepted, recording: UUID, slot: String, person: UUID,
    locale: String
  ) throws
}

extension PeopleService: HistorySampleSaving {
  func saveHistorySample(
    _ accepted: VoiceEnrollmentGate.Accepted, recording: UUID, slot: String, person: UUID,
    locale: String
  ) throws {
    guard let links = try history().linksSnapshot(for: recording),
      links.rows.contains(where: {
        $0.kind == .manualAssign && $0.speakerSlot == slot && $0.personID == person && !$0.stale
          && $0.layoutHash == links.layoutHash
      })
    else { throw HistorySampleError.assignmentChanged }
    guard let record = try coordinator().existingPeople()?.person(id: person) else {
      throw PeopleStoreError.notFound
    }
    let segments = (try history().load(recording))?.segments ?? []
    if record.isSelf && !MicrophoneSpeakers.isMicrophone(slot, in: segments) {
      throw HistorySampleError.ownVoiceNeedsMicrophone
    }
    try save(accepted, for: person, isSelf: record.isSelf, locale: locale, source: .historyTurns)
  }
}

extension PeopleService {
  func ownerVoiceReference() -> OwnerVoiceReference? {
    guard let people = try? coordinator().existingPeople(),
      let all = try? people.people()
    else { return nil }
    var vectors: [[Float]] = []
    for person in all where person.isSelf && person.enabled {
      guard let samples = try? people.samples(of: person.id) else { return nil }
      for sample in samples
      where sample.modelID == VoiceProfileModel.id && sample.dim == VoiceProfileModel.dimension {
        guard let vector = try? people.vector(of: sample.id) else { return nil }
        vectors.append(vector)
      }
    }
    guard !vectors.isEmpty else { return nil }
    return OwnerVoiceReference(
      vectors: vectors, makeVoice: { SpeakerTurnVoice(analyzer: try VoiceSampleAnalyzer.live()) })
  }
}

protocol OwnerVoiceClaiming: Sendable {
  func claimOwner(in recording: UUID) throws -> Bool
}

extension PeopleService: OwnerVoiceClaiming {
  func claimOwner(in recording: UUID) throws -> Bool {
    try DictationOwnerClaim(
      history: try history(), audioDirectory: HistoryAudioFile.directory(in: Paths.data),
      owner: ownerVoiceReference()
    ).run(recording)
  }
}

extension PeopleService {
  func reidentifyHistory(analyzer: VoiceSampleAnalyzer, apply: Bool) throws -> Int {
    try reidentification(analyzer: analyzer).run(apply: apply)
  }

  fileprivate func reidentification(analyzer: VoiceSampleAnalyzer) throws -> HistoryReidentification
  {
    HistoryReidentification(
      history: try history(), coordinator: try coordinator(),
      audioDirectory: HistoryAudioFile.directory(in: Paths.data),
      voice: SpeakerTurnVoice(analyzer: analyzer), mode: autoMode)
  }
}

protocol HistoryRematching: Sendable {
  func canRematch() throws -> Bool
  func rematch(
    apply: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
    progress: @escaping @Sendable (Int, Int) -> Void
  ) throws -> Int
}

protocol HistoryRematchPlanning: HistoryRematching {
  func plan(
    isCancelled: @escaping @Sendable () -> Bool, progress: @escaping @Sendable (Int, Int) -> Void
  ) throws -> HistoryReidentification.Plan
  func apply(
    _ plan: HistoryReidentification.Plan, isCancelled: @escaping @Sendable () -> Bool,
    progress: @escaping @Sendable (Int, Int) -> Void
  ) throws -> Int
}

extension PeopleService: HistoryRematchPlanning {
  func canRematch() throws -> Bool {
    guard let people = try coordinator().existingPeople() else { return false }
    for person in try people.people() where person.enabled {
      let usable = try people.samples(of: person.id).contains {
        $0.modelID == VoiceProfileModel.id && $0.dim == VoiceProfileModel.dimension
      }
      if usable { return true }
    }
    return false
  }

  func rematch(
    apply: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
    progress: @escaping @Sendable (Int, Int) -> Void
  ) throws -> Int {
    try reidentification(analyzer: VoiceSampleAnalyzer.live()).run(
      apply: apply, recordings: recordings, isCancelled: isCancelled, progress: progress)
  }
  func plan(
    isCancelled: @escaping @Sendable () -> Bool, progress: @escaping @Sendable (Int, Int) -> Void
  ) throws -> HistoryReidentification.Plan {
    try reidentification(analyzer: VoiceSampleAnalyzer.live()).plan(
      isCancelled: isCancelled, progress: progress)
  }

  func apply(
    _ plan: HistoryReidentification.Plan, isCancelled: @escaping @Sendable () -> Bool,
    progress: @escaping @Sendable (Int, Int) -> Void
  ) throws -> Int {
    try reidentification(analyzer: VoiceSampleAnalyzer.live()).apply(
      plan, isCancelled: isCancelled, progress: progress)
  }
}
