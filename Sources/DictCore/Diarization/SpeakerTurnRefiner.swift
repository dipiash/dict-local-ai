public enum SpeakerTurnRefiner {
  public struct Window: Equatable, Sendable {
    public let slot: String
    public let start: Double
    public let end: Double
    public init(slot: String, start: Double, end: Double) {
      self.slot = slot
      self.start = start
      self.end = end
    }
  }
}
