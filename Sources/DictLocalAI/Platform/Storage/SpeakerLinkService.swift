import DictStorage
import Foundation

struct PersonChoice: Equatable, Sendable, Identifiable {
  let id: UUID
  let name: String
  let enabled: Bool
  var hasCurrentSample = true
  var isSelf = false
}

struct SpeakerLinkSnapshot: Equatable, Sendable {
  let recording: UUID
  let layoutHash: String
  let assignments: [SpeakerAssignment]
  let people: [PersonChoice]
}

struct SpeakerLinkContext: Equatable, Sendable {
  let recording: UUID
  let layoutHash: String
}

protocol SpeakerLinking: Sendable {
  func snapshot(recording: UUID) throws -> SpeakerLinkSnapshot?
  func assign(_ context: SpeakerLinkContext, slot: String, person: UUID) throws
  func reject(_ context: SpeakerLinkContext, slot: String, person: UUID) throws
  func acceptSuggestion(_ context: SpeakerLinkContext, slot: String, person: UUID, runID: String)
    throws
  func rejectSuggestion(_ context: SpeakerLinkContext, slot: String, person: UUID, runID: String)
    throws
  func reset(_ context: SpeakerLinkContext, slot: String) throws
  func createProfile(name: String, for context: SpeakerLinkContext, slot: String) throws
    -> PersonChoice
  func confirmStale(
    _ context: SpeakerLinkContext, slot: String, expecting: Set<String>, names: [UUID: String]
  ) throws
}
