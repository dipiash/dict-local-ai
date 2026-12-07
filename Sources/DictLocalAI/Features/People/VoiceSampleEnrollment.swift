import DictCore
import DictStorage
import Foundation

enum VoiceSampleEnrollment {
  enum Raw: Sendable {
    case saved(trimmed: Bool)
    case refused(VoiceEnrollmentGate.Refusal)
    case failed(any Error)
  }

  static func run(
    source: () throws -> VoiceSampleSource, analyzer: any VoiceSampleAnalyzing,
    saver: any VoiceSampleSaving, person: UUID, isSelf: Bool, locale: String, kind: SampleSource
  ) -> Raw {
    do {
      let analysis = try analyzer.analyze(source: try source())
      switch analysis.verdict {
      case .refused(let code): return .refused(code)
      case .accepted(let accepted):
        try saver.save(accepted, for: person, isSelf: isSelf, locale: locale, source: kind)
        return .saved(trimmed: analysis.speechTrimmed)
      }
    } catch {
      return .failed(error)
    }
  }
}
