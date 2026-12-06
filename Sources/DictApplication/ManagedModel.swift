public enum ManagedModel: String, CaseIterable, Identifiable, Sendable {
  case ultra
  case nemotron
  case voice

  public static let recognition: [ManagedModel] = [.ultra, .nemotron]

  public var id: String { rawValue }
  public var title: String {
    switch self {
    case .ultra: "Parakeet Ultra"
    case .nemotron: "Nemotron 3 · fast32 + fast128"
    case .voice: "Voice profiles · ResNet34-LM + Silero VAD"
    }
  }
}
