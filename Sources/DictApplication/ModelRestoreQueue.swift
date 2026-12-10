public struct ModelRestoreQueue: Sendable {
  private var startupRequested = false
  private var pending: [ManagedModel] = []
  private var attempted: Set<ManagedModel> = []
  public private(set) var speakerRequested = false

  public init() {}

  public var hasPending: Bool { startupRequested && !pending.isEmpty }

  public mutating func requestStartup() {
    guard !startupRequested else { return }
    startupRequested = true
    pending = [.ultra, .voice] + pending
  }

  public mutating func requestSpeakerModels() {
    speakerRequested = true
    guard !attempted.contains(.nemotron), !pending.contains(.nemotron) else { return }
    pending.append(.nemotron)
  }

  public mutating func takeNext() -> ManagedModel? {
    guard hasPending else { return nil }
    let kind = pending.removeFirst()
    attempted.insert(kind)
    return kind
  }
}
