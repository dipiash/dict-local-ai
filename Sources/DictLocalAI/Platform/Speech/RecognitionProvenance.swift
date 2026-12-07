import Darwin
import DictApplication
import DictCore
import Foundation

enum RecognitionProvenance {
  static var codeSha: String {
    ProcessInfo.processInfo.environment["DICT_CODE_SHA"]
      ?? Bundle.main.object(forInfoDictionaryKey: "DictCodeSha") as? String ?? "unknown"
  }
  static var codeDirty: Bool? {
    if let value = ProcessInfo.processInfo.environment["DICT_CODE_DIRTY"] { return value == "1" }
    return (Bundle.main.object(forInfoDictionaryKey: "DictCodeDirty") as? String).map { $0 == "1" }
  }

  static func hardware() -> SavedRecognition.Hardware {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("hw.model", &buffer, &size, nil, 0)
    return SavedRecognition.Hardware(
      model: String(cString: buffer),
      macos: ProcessInfo.processInfo.operatingSystemVersionString,
      ramBytes: ProcessInfo.processInfo.physicalMemory)
  }

  static func models(preset: String) -> [String: SavedRecognition.Model] {
    [
      "asr": .init(
        name: "parakeet-ultra", repository: ManagedModel.ultra.repository,
        revision: HuggingFaceModels.read(.ultra)?.revision, preset: nil),
      "diarization": .init(
        name: "nemotron-3-diarization", repository: ManagedModel.nemotron.repository,
        revision: HuggingFaceModels.read(.nemotron)?.revision,
        preset: preset),
    ]
  }

  static func record(
    segments: [TranscriptSegment], audit: DiarizationAudit?, preset: String, mode: String? = nil,
    warnings: [String] = []
  ) -> SavedRecognition {
    SavedRecognition(
      segments: segments, audit: audit, models: models(preset: preset), hardware: hardware(),
      codeSha: codeSha, codeDirty: codeDirty, mode: mode,
      warnings: warnings)
  }
}
