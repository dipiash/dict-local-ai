import DictCore
import Foundation

#if os(macOS)
  extension PeopleStore {
    @discardableResult
    public func addSample(
      person: UUID, accepted: VoiceEnrollmentGate.Accepted, source: SampleSource,
      consent: ConsentStatement, now: Date = Date()
    ) throws -> VoiceSampleRecord {
      try addSample(
        person: person, modelID: accepted.modelID, vector: accepted.vector,
        netSpeechSeconds: accepted.netSpeechSeconds, qualityFlags: accepted.qualityFlags,
        source: source, consent: consent, now: now)
    }
  }
#endif
