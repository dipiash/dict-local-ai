@MainActor
public final class ModelInstallScheduler {
  public private(set) var running = false
  public private(set) var automaticVoice = false
  private var queued: ManagedModel?
  private var current: Task<Bool, Never>?
  private let install: @MainActor (ManagedModel) async -> Bool
  private let voiceReady: @MainActor () -> Bool
  private let didChange: @MainActor () -> Void
  private var loop: Task<Void, Never>?

  public init(
    install: @escaping @MainActor (ManagedModel) async -> Bool,
    voiceReady: @escaping @MainActor () -> Bool,
    didChange: @escaping @MainActor () -> Void
  ) {
    self.install = install
    self.voiceReady = voiceReady
    self.didChange = didChange
  }

  public func canStart(_ kind: ManagedModel) -> Bool {
    running ? automaticVoice && kind != .voice && queued == nil : true
  }

  public func start(_ kind: ManagedModel) {
    guard canStart(kind) else { return }
    if running {
      queued = kind
      current?.cancel()
      return
    }
    running = true
    didChange()
    loop = Task { @MainActor in await run(kind) }
  }

  public func waitUntilIdle() async { await loop?.value }

  private func perform(_ kind: ManagedModel) async -> Bool {
    let task = Task { @MainActor in await install(kind) }
    current = task
    defer { current = nil }
    return await task.value
  }

  private func run(_ first: ManagedModel) async {
    var next: ManagedModel? = first
    while let kind = next {
      next = nil
      let installed = await perform(kind)
      if let model = queued {
        queued = nil
        next = model
        continue
      }
      guard installed, kind != .voice, !voiceReady() else { continue }
      automaticVoice = true
      didChange()
      _ = await perform(.voice)
      automaticVoice = false
      next = queued
      queued = nil
    }
    running = false
    didChange()
  }
}
