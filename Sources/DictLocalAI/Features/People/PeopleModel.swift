import Combine
import DictApplication
import DictCore
import DictStorage
import Foundation

struct SampleRow: Identifiable, Equatable, Sendable {
  let id: UUID
  let source: SampleSource
  let seconds: Double
  let createdAt: Date
}

struct PersonRow: Identifiable, Equatable, Sendable {
  let id: UUID
  let name: String
  let isSelf: Bool
  let enabled: Bool
  let voiceConfirmed: Bool
  let samples: [SampleRow]

  var readiness: VoiceSampleSetPolicy.Readiness {
    VoiceSampleSetPolicy().readiness(sampleSpeechSeconds: samples.map(\.seconds))
  }

  var canBeMerged: Bool { samples.isEmpty && !isSelf }

  init(_ entry: PersonEntry) {
    let person = entry.person
    id = person.id
    name = person.displayName
    isSelf = person.isSelf
    enabled = person.enabled
    voiceConfirmed =
      person.isSelf && person.selfVerifiedAt != nil
      && person.selfVerifiedSetVersion == person.sampleSetVersion
    samples = entry.samples.map {
      SampleRow(id: $0.id, source: $0.source, seconds: $0.netSpeechSeconds, createdAt: $0.createdAt)
    }
  }
}

struct DeletionPreview: Equatable, Sendable {
  let person: UUID
  let recordings: Int
}

struct MergePreview: Equatable, Sendable {
  let source: UUID
  let target: UUID
  let conflicts: Int
}

enum ConfirmResult: Equatable, Sendable {
  case done, failed
  case needsReconfirmation
}

@MainActor
final class PeopleModel: ObservableObject {
  @Published private(set) var rows: [PersonRow] = []
  @Published private(set) var loaded = false
  @Published private(set) var busy = false
  @Published private(set) var failure: String?
  @Published private(set) var deletionPreview: DeletionPreview?
  @Published private(set) var mergePreview: MergePreview?
  @Published private(set) var previewFailure: String?
  private let service: any PeopleServing
  private var previewTicket = 0

  init(service: any PeopleServing) { self.service = service }

  var hasSelf: Bool { rows.contains { $0.isSelf } }

  static func visibleRows(_ rows: [PersonRow], query: String) -> [PersonRow] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return rows }
    return rows.filter { $0.name.localizedCaseInsensitiveContains(needle) }
  }

  func reload() async { _ = await perform { _ in () } }

  @discardableResult
  func addPerson(name: String) async -> Bool { await create(name: name, isSelf: false) }

  @discardableResult
  func addSelf(name: String) async -> Bool { await create(name: name, isSelf: true) }

  private func create(name: String, isSelf: Bool) async -> Bool {
    guard !trimmed(name).isEmpty else {
      failure = L10n.text("people.error-name-required")
      return false
    }
    return await perform { try $0.create(name: name, isSelf: isSelf) }
  }

  @discardableResult
  func rename(_ id: UUID, to name: String) async -> Bool {
    guard !trimmed(name).isEmpty else {
      failure = L10n.text("people.error-name-required")
      return false
    }
    return await perform { try $0.rename(id, to: name) }
  }

  func setEnabled(_ id: UUID, _ enabled: Bool) async {
    _ = await perform { try $0.setEnabled(id, enabled) }
  }

  @discardableResult
  func revokeSample(_ id: UUID) async -> Bool {
    await perform { try $0.revokeSample(id) }
  }

  func loadDeletionPreview(for id: UUID) async {
    let ticket = startPreview()
    let service = service
    let result = await count { try service.linkedRecordings(of: id) }
    guard ticket == previewTicket else { return }
    switch result {
    case .success(let recordings):
      deletionPreview = DeletionPreview(person: id, recordings: recordings)
    case .failure(let error): previewFailure = Self.message(for: error)
    }
  }

  func loadMergePreview(source: UUID, target: UUID) async {
    let ticket = startPreview()
    let service = service
    let result = await count { try service.mergeConflicts(source: source, target: target) }
    guard ticket == previewTicket else { return }
    switch result {
    case .success(let conflicts):
      mergePreview = MergePreview(source: source, target: target, conflicts: conflicts)
    case .failure(let error): previewFailure = Self.message(for: error)
    }
  }

  func clearPreviews() {
    previewTicket += 1
    deletionPreview = nil
    mergePreview = nil
    previewFailure = nil
  }

  func confirmDelete(_ id: UUID, removeNames: Bool) async -> ConfirmResult {
    guard let preview = deletionPreview, preview.person == id else { return .failed }
    let ticket = previewTicket
    let result = await run {
      try $0.delete(id, removeNames: removeNames, expectedRecordings: preview.recordings)
    }
    if case .success? = result { return .done }
    if case .failure(let error)? = result, case VoiceDataError.impactChanged(let now) = error {
      guard ticket == previewTicket else { return .needsReconfirmation }
      deletionPreview = DeletionPreview(person: id, recordings: now)
      failure = Self.message(for: error)
      return .needsReconfirmation
    }
    return .failed
  }

  func confirmMerge(source: UUID, target: UUID) async -> ConfirmResult {
    guard let preview = mergePreview, preview.source == source, preview.target == target else {
      return .failed
    }
    let ticket = previewTicket
    let result = await run {
      try $0.merge(source: source, into: target, expectedConflicts: preview.conflicts)
    }
    if case .success? = result { return .done }
    if case .failure(let error)? = result, case VoiceDataError.impactChanged(let now) = error {
      guard ticket == previewTicket else { return .needsReconfirmation }
      mergePreview = MergePreview(source: source, target: target, conflicts: now)
      failure = Self.message(for: error)
      return .needsReconfirmation
    }
    return .failed
  }

  func dismissFailure() { failure = nil }

  private func startPreview() -> Int {
    previewTicket += 1
    deletionPreview = nil
    mergePreview = nil
    previewFailure = nil
    failure = nil
    return previewTicket
  }

  private func count(_ work: @escaping @Sendable () throws -> Int) async -> Result<Int, Error> {
    do { return .success(try await Task.detached { try work() }.value) } catch {
      return .failure(error)
    }
  }

  private func trimmed(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func perform(_ work: @escaping @Sendable (any PeopleServing) throws -> Void) async -> Bool
  {
    if case .success? = await run(work) { return true }
    return false
  }

  private func run(_ work: @escaping @Sendable (any PeopleServing) throws -> Void) async
    -> Result<Void, Error>?
  {
    guard !busy else { return nil }
    busy = true
    failure = nil
    defer { busy = false }
    let service = service
    var outcome: Result<Void, Error> = .success(())
    do {
      try await Task.detached { try work(service) }.value
    } catch {
      outcome = .failure(error)
      if case VoiceDataError.impactChanged = error {} else { failure = Self.message(for: error) }
    }
    do {
      let entries = try await Task.detached { try service.load() }.value
      rows = entries.map(PersonRow.init)
      loaded = true
    } catch {
      if failure == nil {
        if case .success = outcome {
          failure = L10n.text("people.error-refresh")
        } else {
          failure = Self.message(for: error)
        }
      }
    }
    return outcome
  }

  static func message(for error: Error) -> String {
    switch error {
    case let error as PeopleStoreError:
      switch error {
      case .busy, .replaced: return L10n.text("people.error-busy")
      case .keyAbsent: return L10n.text("people.error-key-absent")
      case .keyDenied: return L10n.text("people.error-key-denied")
      case .keyUnavailable: return L10n.text("people.error-key-unavailable")
      case .invalid: return L10n.text("people.error-name-required")
      case .notFound: return L10n.text("people.error-not-found")
      case .corrupt, .unsupportedVersion: return L10n.text("people.error-damaged")
      case .dimensionMismatch, .decryptionFailed, .storage: return L10n.text("people.error-generic")
      }
    case let error as VoiceDataError:
      switch error {
      case .mergeSourceHasSamples: return L10n.text("people.error-merge-samples")
      case .anotherProcessIsPurging, .deleteAllPending, .personPurgePending:
        return L10n.text("people.error-purge-pending")
      case .impactChanged: return L10n.text("people.error-impact-changed")
      case .sameProfile: return L10n.text("people.error-same-profile")
      case .linksRemain, .keyStillPresent, .folderRemains:
        return L10n.text("people.error-delete-incomplete")
      }
    case let error as VoiceLinkError:
      if error == .blocked { return L10n.text("people.error-purge-pending") }
      return L10n.text("people.error-generic")
    case is RecordingStorageError: return L10n.error(error)
    default: return L10n.text("people.error-generic")
    }
  }
}
