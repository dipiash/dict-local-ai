import Combine
import DictStorage
import Foundation

@MainActor
final class SpeakerLinksModel: ObservableObject {
  @Published private(set) var links: [String: SpeakerSlotLink] = [:]
  @Published private(set) var people: [PersonChoice] = []
  @Published private(set) var failure: String?
  @Published private(set) var busy = false
  @Published private(set) var preselected: Preselection?
  @Published private(set) var creatingSlot: String?

  struct Preselection: Equatable {
    let slot: String
    let person: PersonChoice
  }
  private(set) var recording: UUID?
  private var layoutHash: String?
  private let service: any SpeakerLinking
  private var ticket = 0

  init(service: any SpeakerLinking) { self.service = service }

  var shownContext: SpeakerLinkContext? {
    guard let recording, let layoutHash else { return nil }
    return SpeakerLinkContext(recording: recording, layoutHash: layoutHash)
  }

  func show(recording: UUID?) async {
    ticket += 1
    self.recording = recording
    links = [:]
    people = []
    layoutHash = nil
    failure = nil
    preselected = nil
    creatingSlot = nil
    guard recording != nil else { return }
    if let error = await refresh() { failure = Self.message(for: error) }
  }

  func profileNames(typed: [String: String], shownOn context: SpeakerLinkContext?) -> [String:
    String]
  {
    guard let context, context == shownContext else { return [:] }
    return SpeakerLinkResolver.profileNames(links: links, typed: typed)
  }

  func link(for slot: String, on context: SpeakerLinkContext?) -> SpeakerSlotLink {
    guard let context, context == shownContext else { return SpeakerSlotLink() }
    return links[slot] ?? SpeakerSlotLink()
  }

  func refreshLinks() async {
    guard recording != nil, !busy else { return }
    _ = await refresh()
  }

  @discardableResult
  func acceptSuggestion(
    slot: String, person: UUID, runID: String, on context: SpeakerLinkContext
  ) async -> Bool {
    await perform(context) {
      try $0.acceptSuggestion($1, slot: slot, person: person, runID: runID)
    }
  }

  @discardableResult
  func rejectSuggestion(
    slot: String, person: UUID, runID: String, on context: SpeakerLinkContext
  ) async -> Bool {
    await perform(context) {
      try $0.rejectSuggestion($1, slot: slot, person: person, runID: runID)
    }
  }

  @discardableResult
  func assign(slot: String, person: UUID, on context: SpeakerLinkContext) async -> Bool {
    await perform(context) { try $0.assign($1, slot: slot, person: person) }
  }

  @discardableResult
  func reject(slot: String, person: UUID, on context: SpeakerLinkContext) async -> Bool {
    await perform(context) { try $0.reject($1, slot: slot, person: person) }
  }

  @discardableResult
  func reset(slot: String, on context: SpeakerLinkContext) async -> Bool {
    await perform(context) { try $0.reset($1, slot: slot) }
  }

  @discardableResult
  func confirmStale(
    slot: String, expecting: Set<String>, names: [UUID: String], on context: SpeakerLinkContext
  ) async -> Bool {
    await perform(context) {
      try $0.confirmStale($1, slot: slot, expecting: expecting, names: names)
    }
  }

  func beginCreation(slot: String) { creatingSlot = slot }
  func cancelCreation() { creatingSlot = nil }

  @discardableResult
  func createAndAssign(name: String, slot: String, on context: SpeakerLinkContext) async -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      failure = L10n.text("people.error-name-required")
      return false
    }
    return await perform(context) { service, context in
      let person = try service.createProfile(name: trimmed, for: context, slot: slot)
      do { try service.assign(context, slot: slot, person: person.id) } catch {
        throw PartialCreation(person: person, cause: error)
      }
    } onFailure: { [weak self] error in
      guard let partial = error as? PartialCreation else { return nil }
      self?.preselected = Preselection(slot: slot, person: partial.person)
      return L10n.text("speaker-link.error-partial", partial.person.name)
    }
  }

  private struct PartialCreation: Error {
    let person: PersonChoice
    let cause: Error
  }

  private func perform(
    _ context: SpeakerLinkContext,
    _ work: @escaping @Sendable (any SpeakerLinking, SpeakerLinkContext) throws -> Void,
    onFailure: ((Error) -> String?)? = nil
  ) async -> Bool {
    guard context.recording == recording, !busy else { return false }
    guard context == shownContext else {
      failure = L10n.text("speaker-link.error-changed")
      _ = await refresh()
      return false
    }
    busy = true
    failure = nil
    defer { busy = false }
    let mine = ticket
    let service = service
    var saved = true
    var failed: Error?
    do {
      try await Task.detached { try work(service, context) }.value
    } catch {
      saved = false
      failed = error
      DiagnosticLog.shared.event(
        "history-ui", "speaker_link_failed", "error_type=\(type(of: error))")
    }
    guard mine == ticket else { return saved }
    if let failed {
      let cause = (failed as? PartialCreation)?.cause ?? failed
      failure = onFailure?(failed) ?? Self.message(for: cause)
    } else {
      preselected = nil
    }
    if closesCreation(failed) { creatingSlot = nil }
    if await refresh() != nil, saved { failure = L10n.text("speaker-link.error-refresh") }
    return saved
  }

  private func closesCreation(_ error: Error?) -> Bool {
    error == nil || error is PartialCreation
  }

  private func refresh() async -> Error? {
    guard let id = recording else { return nil }
    let mine = ticket
    let service = service
    do {
      let snapshot = try await Task.detached { try service.snapshot(recording: id) }.value
      guard mine == ticket else { return nil }
      guard let snapshot else {
        links = [:]
        people = []
        layoutHash = nil
        return nil
      }
      links = SpeakerLinkResolver.links(snapshot)
      people = snapshot.people
      layoutHash = snapshot.layoutHash
      return nil
    } catch {
      guard mine == ticket else { return nil }
      DiagnosticLog.shared.event(
        "history-ui", "speaker_link_read_failed", "error_type=\(type(of: error))")
      return error
    }
  }

  static func message(for error: Error) -> String {
    switch error {
    case let error as VoiceLinkError:
      switch error {
      case .layoutMismatch, .slotMissing, .recordingMissing:
        return L10n.text("speaker-link.error-changed")
      case .resultRejected(.slotChanged), .resultRejected(.layoutChanged),
        .resultRejected(.runSuperseded):
        return L10n.text("speaker-link.error-changed")
      case .resultRejected(.personNotEligible): return L10n.text("speaker-link.error-person")
      case .blocked, .purgeOverlaps: return L10n.text("people.error-purge-pending")
      case .resultRejected: return L10n.text("people.error-generic")
      }
    default: return PeopleModel.message(for: error)
    }
  }
}
