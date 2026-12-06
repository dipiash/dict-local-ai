import DictCore

public protocol SpeakerWindowEmbedding: Sendable {
  var modelName: String { get }
  func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]]
}
