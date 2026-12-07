import CoreML
import DictCore
import DictSpeakerEmbedding
import FluidAudio
import Foundation

final class SpeakerWindowEmbedder: SpeakerWindowEmbedding, @unchecked Sendable {
  static let modelName = "wespeaker_v2.mlmodelc"
  var modelName: String { Self.modelName }
  private let extractor: EmbeddingExtractor
  private let mask = [[Float]](repeating: [Float](repeating: 1, count: 589), count: 1)

  init(modelDirectory: URL) throws {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .all
    let model = try MLModel(
      contentsOf: modelDirectory.appendingPathComponent(Self.modelName),
      configuration: configuration)
    extractor = EmbeddingExtractor(embeddingModel: model)
  }

  func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
    try windows.map { window in
      let first = max(0, Int((window.start * 16_000).rounded()))
      let last = min(samples.count, Int((window.end * 16_000).rounded()))
      guard first < last else { return [Float](repeating: 0, count: 256) }
      return try extractor.getEmbeddings(audio: Array(samples[first..<last]), masks: mask)[0]
    }
  }
}
