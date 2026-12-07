import DictCore
import DictSpeakerEmbedding
import Foundation

@testable import DictLocalAI

enum HistoryVoiceFixtures {
  struct AlwaysSpeech: SileroFrameModel, Sendable {
    func predict(input: [Float], state: SileroVadState) throws -> (
      probability: Float, state: SileroVadState
    ) { (1, state) }
  }

  struct ContentEmbedder: SpeakerWindowEmbedding {
    var modelName: String { "fake" }
    func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
      windows.map { window in
        let first = min(samples.count - 1, Int(window.start * 16_000))
        let last = min(samples.count, first + Int((window.end - window.start) * 16_000))
        let part = samples[first..<max(first + 1, last)]
        let mean = part.reduce(0, +) / Float(part.count)
        let spread = part.map { abs($0 - mean) }.reduce(0, +) / Float(part.count)
        return mean > 0.15
          ? [0, 1, spread, Float(part.count % 7) / 100]
          : [1, 0, spread, Float(part.count % 7) / 100]
      }
    }
  }

  struct HookedEmbedder: SpeakerWindowEmbedding {
    let hook: @Sendable () -> Void
    var modelName: String { "fake" }
    func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
      hook()
      return try ContentEmbedder().embeddings(samples: samples, windows: windows)
    }
  }

  static func analyzer(whileEmbedding hook: (@Sendable () -> Void)? = nil) -> VoiceSampleAnalyzer {
    VoiceSampleAnalyzer(
      gate: VoiceEnrollmentGate(modelID: VoiceProfileModel.id, dimension: 4),
      frameModel: AlwaysSpeech(),
      embedder: hook.map { HookedEmbedder(hook: $0) } ?? ContentEmbedder())
  }

  static func writeWAV(_ samples: [Float], to url: URL) throws {
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    let bytes = UInt32(samples.count * 2)
    data.append(contentsOf: Array("RIFF".utf8))
    put(36 + bytes)
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    put(UInt32(16))
    put(UInt16(1))
    put(UInt16(1))
    put(UInt32(16_000))
    put(UInt32(32_000))
    put(UInt16(2))
    put(UInt16(16))
    data.append(contentsOf: Array("data".utf8))
    put(bytes)
    for sample in samples { put(Int16(max(-32_768, min(32_767, (sample * 32_768).rounded())))) }
    try data.write(to: url)
  }

  static func voice(_ level: Float, seconds: Double, phase: Int = 0) -> [Float] {
    (0..<Int(seconds * 16_000)).map { index in
      level + 0.01 * Float(((index + phase) % 40) - 20) / 20
    }
  }

  static func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-history-voice-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
