import DictCore
import DictStorage
import Foundation

struct SpeakerSlotLink: Equatable, Sendable {
  var assigned: PersonChoice?
  var suggested: PersonChoice?
  var suggestedRunID: String?
  var applied: PersonChoice?
  var appliedRunID: String?
  var rejected: [PersonChoice] = []
  var pendingKeys: Set<String> = []
  var pendingPeople: [PendingPerson] = []
  var needsConfirmation: Bool { !pendingKeys.isEmpty }
  var pendingNames: [UUID: String] {
    Dictionary(
      pendingPeople.compactMap { pending in pending.person.map { (pending.personID, $0.name) } },
      uniquingKeysWith: { first, _ in first })
  }
}

struct PendingPerson: Equatable, Sendable {
  let personID: UUID
  let person: PersonChoice?
  let rejected: Bool
}

enum SpeakerLinkResolver {
  static func showsAutomaticLink(mode: AutoMode?) -> Bool { mode != nil }

  static func links(_ snapshot: SpeakerLinkSnapshot) -> [String: SpeakerSlotLink] {
    let known = Dictionary(uniqueKeysWithValues: snapshot.people.map { ($0.id, $0) })
    var result: [String: SpeakerSlotLink] = [:]
    for row in snapshot.assignments {
      var link = result[row.speakerSlot] ?? SpeakerSlotLink()
      let person = known[row.personID]
      let applies = !row.stale && row.layoutHash == snapshot.layoutHash
      switch row.kind {
      case .manualAssign, .manualReject:
        let rejected = row.kind == .manualReject
        if applies {
          if rejected {
            if let person { link.rejected.append(person) }
          } else {
            link.assigned = person
          }
        } else {
          link.pendingKeys.insert(row.pendingKey)
          link.pendingPeople.append(
            PendingPerson(personID: row.personID, person: person, rejected: rejected))
        }
      case .auto:
        if applies, showsAutomaticLink(mode: row.mode), let person, person.enabled,
          person.hasCurrentSample, let runID = row.runID
        {
          if row.mode == .applied {
            link.applied = person
            link.appliedRunID = runID
          } else {
            link.suggested = person
            link.suggestedRunID = runID
          }
        }
      }
      result[row.speakerSlot] = link
    }
    for (slot, link) in result where link.assigned != nil {
      result[slot]?.suggested = nil
      result[slot]?.suggestedRunID = nil
      result[slot]?.applied = nil
      result[slot]?.appliedRunID = nil
    }
    return result
  }

  static func profileNames(
    links: [String: SpeakerSlotLink], typed: [String: String]
  ) -> [String: String] {
    var names: [String: String] = [:]
    for (slot, link) in links {
      if let assigned = link.assigned {
        names[slot] = assigned.name
      } else if typed[slot]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
        let applied = link.applied
      {
        names[slot] = applied.name
      }
    }
    return names
  }
}

extension FileTranscript {
  func showingProfileNames(_ names: [String: String]) -> FileTranscript {
    var copy = self
    for (slot, name) in names { copy.speakerNames[slot] = name }
    return copy
  }
}
