import CoreML
import DictCore
import DictSpeakerEmbedding
import Foundation

enum VoiceProfileModel {
  static let id = "wespeaker-resnet34-lm-coreml"
  static let dimension = 256
  static let revision = VoiceModelManifest.revision
  static let weightsSHA256 = VoiceModelManifest.weightsSHA256

  static func verifiedDirectory() -> URL? {
    guard let receipt = HuggingFaceModels.read(.voice) else { return nil }
    return HuggingFaceModels.verifiedDirectory(
      .voice, receipt: receipt, root: HuggingFaceModels.installationsRoot(.voice))
  }
}

enum VoiceSampleError: Error, Equatable {
  case modelsMissing
}

extension SpeechSegmenterSettings {
  static let voiceSample = SpeechSegmenterSettings(
    threshold: SpeechSegmenterSettings.fileGate.threshold,
    exitThreshold: SpeechSegmenterSettings.fileGate.exitThreshold,
    minSpeechMs: SpeechSegmenterSettings.fileGate.minSpeechMs,
    minSilenceMs: SpeechSegmenterSettings.fileGate.minSilenceMs, padMs: 0)
}

protocol VoiceSampleAnalyzing: Sendable {
  func analyze(source: VoiceSampleSource) throws -> VoiceSampleAnalysis
}

extension VoiceSampleAnalyzing {
  func analyze(samples: [Float]) throws -> VoiceSampleAnalysis {
    try analyze(source: VoiceSampleSource(samples: samples))
  }
}

struct VoiceSampleAnalysis: Sendable {
  let verdict: VoiceEnrollmentGate.Verdict
  let speechTrimmed: Bool
  var segments: [VoiceEnrollmentGate.SpeechSegment] = []
  var windowStarts: [Int] = []
}

struct VoiceSampleAnalyzer: VoiceSampleAnalyzing {
  let gate: VoiceEnrollmentGate
  let frameModel: any SileroFrameModel & Sendable
  let embedder: any SpeakerWindowEmbedding

  static func live(directory: URL? = nil) throws -> VoiceSampleAnalyzer {
    guard let directory = directory ?? VoiceProfileModel.verifiedDirectory() else {
      throw VoiceSampleError.modelsMissing
    }
    let fileManager = FileManager.default
    for name in [SpeakerWindowEmbedder.modelName, SileroCoreMLModel.modelName]
    where !fileManager.fileExists(atPath: directory.appendingPathComponent(name).path) {
      throw VoiceSampleError.modelsMissing
    }
    let embedder = try SpeakerWindowEmbedder(modelDirectory: directory)
    let silero = try SileroCoreMLModel(modelDirectory: directory, computeUnits: .cpuOnly)
    return VoiceSampleAnalyzer(
      gate: VoiceEnrollmentGate(
        modelID: VoiceProfileModel.id, dimension: VoiceProfileModel.dimension),
      frameModel: silero,
      embedder: embedder)
  }

  static let maximumSpeechSeconds = 60

  static func firstSpeech(_ segments: [Range<Int>], seconds: Int) -> (
    segments: [Range<Int>], trimmed: Bool
  ) {
    var left = seconds * VoiceSampleAudio.sampleRate
    var kept: [Range<Int>] = []
    for segment in segments {
      guard left > 0 else { return (kept, true) }
      if segment.count > left {
        kept.append(segment.lowerBound..<(segment.lowerBound + left))
        return (kept, true)
      }
      kept.append(segment)
      left -= segment.count
    }
    return (kept, false)
  }

  func vad(_ samples: [Float]) throws -> [Range<Int>] {
    let probabilities = try SileroSpeechStream.probabilities(for: samples, model: frameModel)
    return SpeechSegmenter.segments(
      probabilities: probabilities, sampleCount: samples.count, settings: .voiceSample)
  }
}
