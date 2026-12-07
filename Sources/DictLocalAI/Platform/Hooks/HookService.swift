import Combine
import DictCore
import Foundation
import Synchronization

@MainActor
final class HookService: ObservableObject {
  struct Row: Identifiable, Equatable {
    let id: Int
    let event: HookEvent
    let command: String
    let enabled: Bool
    let network: Bool
    let failure: HookFailure?
  }

  static func make(isEnabled: @escaping () -> Bool) -> HookService {
    HookService(file: HookConfigurationFile(directory: Paths.data), isEnabled: isEnabled)
  }

  typealias Indexed = (index: Int, hook: HookDefinition)

  struct Plan {
    let hooks: [Indexed]
    let version: Int
    var fingerprint: HookConfigurationFile.Fingerprint?
  }

  static let maximumQueuedNotifications = 8
  static let maximumPendingDecisions = 64

  private struct Gate {
    var enabled: Bool
  }

  private final class GateBox: Sendable {
    private let mutex: Mutex<Gate>
    init(_ gate: Gate) { mutex = Mutex(gate) }
    func withLock<R>(_ body: (inout Gate) -> R) -> R { mutex.withLock { body(&$0) } }
  }

  @Published private(set) var rows: [Row] = []
  @Published private(set) var configurationError: HookConfigurationError?
  let file: HookConfigurationFile
  private let log: (String, String, String) -> Void
  private let limits: HookLimits
  private let chainSeconds: Double
  private let gate: GateBox
  private var definitions: [HookDefinition] = []
  private var version = 0
  private var loaded = false
  private var loadedFingerprint: HookConfigurationFile.Fingerprint?
  private let read: @Sendable () -> HookConfigurationFile.Loaded
  private var pendingDecisions = 0
  private var decisionTail: Task<Task<Void, Never>?, Never>?
  private var failures: [Int: HookFailure] = [:]
  private var notificationTail: Task<Void, Never>?
  private var queuedNotifications = 0

  private final class CancelFlag: Sendable {
    private let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
  }

  init(
    file: HookConfigurationFile, isEnabled: @escaping () -> Bool,
    limits: HookLimits = .standard,
    chainSeconds: Double = HookEvent.dictationBeforeInsert.maximumTimeoutSeconds,
    log: @escaping (String, String, String) -> Void = { DiagnosticLog.shared.event($0, $1, $2) },
    read: (@Sendable () -> HookConfigurationFile.Loaded)? = nil
  ) {
    self.file = file
    self.read = read ?? { file.read() }
    self.limits = limits
    self.chainSeconds = chainSeconds
    self.log = log
    gate = GateBox(Gate(enabled: isEnabled()))
  }

  var isOn: Bool { gate.withLock { $0.enabled } }

  func switchChanged(to value: Bool) {
    gate.withLock { $0.enabled = value }
  }

  func follow(_ values: some Publisher<Bool, Never>) -> AnyCancellable {
    values.sink { [weak self] value in self?.switchChanged(to: value) }
  }

  func load() async {
    let read = read
    let loaded = await Task.detached { read() }.value
    apply(loaded.result)
    self.loaded = true
    loadedFingerprint = loaded.fingerprint
  }

  func prepareFile() throws -> URL {
    try file.createIfMissing()
    return file.url
  }

  private func apply(_ result: Result<[HookDefinition], HookConfigurationError>) {
    var newDefinitions = definitions
    var newError = configurationError
    switch result {
    case .success(let list):
      newDefinitions = list
      newError = nil
    case .failure(let error):
      newDefinitions = []
      newError = error
    }
    if newDefinitions != definitions || newError != configurationError {
      version += 1
      failures = [:]
    }
    definitions = newDefinitions
    configurationError = newError
    publish()
  }

  private var isFresh: Bool { loaded && file.stamp() == loadedFingerprint }

  private func hasHooks(for event: HookEvent) -> Bool {
    configurationError == nil && definitions.contains { $0.enabled && $0.event == event }
  }

  func activeHooks(for event: HookEvent) async -> Plan {
    guard isOn else { return Plan(hooks: [], version: version, fingerprint: nil) }
    await load()
    if let configurationError {
      log("hooks", "config_invalid", "reason=\(configurationError.code)")
      return Plan(hooks: [], version: version, fingerprint: nil)
    }
    let hooks = definitions.enumerated().compactMap { index, hook in
      hook.enabled && hook.event == event ? (index, hook) : nil
    }
    return Plan(hooks: hooks, version: version, fingerprint: loadedFingerprint)
  }

  private func isCurrent(_ plan: Plan) async -> Bool {
    guard isOn else { return false }
    await load()
    return isOn && configurationError == nil && version == plan.version
  }

  func newChainDeadline() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds + UInt64(chainSeconds * 1e9)
  }

  func transform(
    _ text: String, transcript: FileTranscript, plan: Plan, deadline: UInt64,
    date: Date = Date()
  ) async -> String {
    var current = text
    for (index, hook) in plan.hooks {
      guard !Task.isCancelled, await isCurrent(plan) else { return text }
      let input = await payload(hook.event, current, transcript, date)
      guard let input, !Task.isCancelled else { return text }
      let result: HookRunResult
      if DispatchTime.now().uptimeNanoseconds >= deadline {
        result = HookRunResult(
          exitCode: nil, seconds: 0, outputBytes: 0, output: nil, failure: .chainTimeout)
      } else {
        result = await execute(
          hook, input: input, captureOutput: true, deadline: deadline, plan: plan)
      }
      record(result, index: index, event: hook.event, version: plan.version)
      guard !Task.isCancelled, result.failure == nil, let output = result.output else {
        return text
      }
      current = output
    }
    return current
  }

  static let backstopGraceNanoseconds: UInt64 = 100_000_000

  func beforeInsert(_ text: String, transcript: FileTranscript) async -> String? {
    let deadline = newChainDeadline()
    let race = Race(fallback: text)
    let answer = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
        race.continuation = continuation
        race.worker = Task { @MainActor [self] in
          let plan = await activeHooks(for: .dictationBeforeInsert)
          var answer = text
          if !plan.hooks.isEmpty, !Task.isCancelled {
            answer = await transform(text, transcript: transcript, plan: plan, deadline: deadline)
          }
          race.send(answer)
        }
        race.timer = Task { @MainActor [self] in
          let limit = deadline + Self.backstopGraceNanoseconds
          let now = DispatchTime.now().uptimeNanoseconds
          if limit > now { try? await Task.sleep(nanoseconds: limit - now) }
          guard !Task.isCancelled, race.send(text) else { return }
          race.worker?.cancel()
          log("hooks", "chain_timeout", "event=\(HookEvent.dictationBeforeInsert.rawValue)")
        }
      }
    } onCancel: {
      Task { @MainActor in
        race.worker?.cancel()
        race.send(text)
      }
    }
    return answer == text ? nil : answer
  }

  @MainActor
  private final class Race {
    let fallback: String
    var continuation: CheckedContinuation<String, Never>?
    var worker: Task<Void, Never>?
    var timer: Task<Void, Never>?
    private var sent = false

    init(fallback: String) { self.fallback = fallback }

    @discardableResult
    func send(_ value: String) -> Bool {
      guard !sent else { return false }
      sent = true
      timer?.cancel()
      continuation?.resume(returning: value)
      return true
    }
  }

  @discardableResult
  func fileTranscribed(_ transcript: FileTranscript) -> Task<Void, Never> {
    guard !transcript.segments.isEmpty else { return Task {} }
    return notify(.fileTranscribed, transcript: transcript)
  }

  @discardableResult
  func notify(
    _ event: HookEvent, transcript: FileTranscript, text: String? = nil
  ) -> Task<Void, Never> {
    guard isOn else { return Task {} }
    let date = Date()
    if isFresh {
      return hasHooks(for: event) ? enqueue(event, transcript, text, date) : Task {}
    }
    guard pendingDecisions < Self.maximumPendingDecisions else {
      log("hooks", "dropped", "event=\(event.rawValue)")
      return Task {}
    }
    pendingDecisions += 1
    let previous = decisionTail
    let cancel = CancelFlag()
    let decision = Task { @MainActor () -> Task<Void, Never>? in
      _ = await previous?.value
      await load()
      pendingDecisions -= 1
      guard !cancel.isSet, isOn, hasHooks(for: event) else { return nil }
      return enqueue(event, transcript, text, date, cancel: cancel)
    }
    decisionTail = decision
    return Task { @MainActor in
      await withTaskCancellationHandler {
        let queued = await decision.value
        if cancel.isSet { queued?.cancel() }
        await withTaskCancellationHandler {
          await queued?.value
        } onCancel: {
          queued?.cancel()
        }
      } onCancel: {
        cancel.set()
        decision.cancel()
      }
    }
  }

  private func enqueue(
    _ event: HookEvent, _ transcript: FileTranscript, _ text: String?, _ date: Date,
    cancel: CancelFlag? = nil
  ) -> Task<Void, Never> {
    guard queuedNotifications < Self.maximumQueuedNotifications else {
      log("hooks", "dropped", "event=\(event.rawValue)")
      return Task {}
    }
    queuedNotifications += 1
    let previous = notificationTail
    let task = Task { @MainActor in
      defer { queuedNotifications -= 1 }
      func cancelled() -> Bool { Task.isCancelled || cancel?.isSet == true }
      await previous?.value
      guard !cancelled() else { return }
      let plan = await activeHooks(for: event)
      guard !plan.hooks.isEmpty, !cancelled() else { return }
      let input = await Task.detached {
        HookPayload.data(
          event: event,
          text: text ?? transcript.segments.map(\.text).joined(separator: " "),
          transcript: transcript, date: date)
      }.value
      guard let input, !cancelled() else { return }
      for (index, hook) in plan.hooks {
        guard !cancelled(), await isCurrent(plan) else { return }
        let result = await execute(
          hook, input: input, captureOutput: false, deadline: nil, plan: plan)
        record(result, index: index, event: event, version: plan.version)
      }
    }
    notificationTail = task
    return task
  }

  private func payload(
    _ event: HookEvent, _ text: String, _ transcript: FileTranscript, _ date: Date
  ) async -> Data? {
    await Task.detached {
      HookPayload.data(event: event, text: text, transcript: transcript, date: date)
    }.value
  }

  private func execute(
    _ hook: HookDefinition, input: Data, captureOutput: Bool, deadline: UInt64?, plan: Plan
  ) async -> HookRunResult {
    let limits = limits
    let gate = gate
    let file = file
    let stop = Mutex(false)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(
            returning: HookProcessRunner.run(
              hook, input: input, captureOutput: captureOutput, limits: limits,
              deadline: deadline, cancelled: { stop.withLock { $0 } },
              startGuard: { start in
                gate.withLock { state in
                  guard state.enabled, !stop.withLock({ $0 }), file.stamp() == plan.fingerprint
                  else { return nil }
                  return start()
                }
              }))
        }
      }
    } onCancel: {
      gate.withLock { _ in stop.withLock { $0 = true } }
    }
  }

  private func record(_ result: HookRunResult, index: Int, event: HookEvent, version: Int) {
    var fields = "event=\(event.rawValue) index=\(index)"
    if let code = result.exitCode { fields += " exit=\(code)" }
    fields += " ms=\(Int(result.seconds * 1000)) bytes=\(result.outputBytes)"
    fields += " reason=\(result.failure?.rawValue ?? "none")"
    log("hooks", "run", fields)
    if result.cleanupIncomplete {
      log("hooks", "cleanup_incomplete", "event=\(event.rawValue) index=\(index)")
    }
    guard version == self.version else { return }
    failures[index] = result.failure == .cancelled ? nil : result.failure
    publish()
  }

  private func publish() {
    rows = definitions.enumerated().map { index, hook in
      Row(
        id: index, event: hook.event, command: hook.command, enabled: hook.enabled,
        network: hook.network, failure: failures[index])
    }
  }
}

enum HookPayload {
  static let schemaVersion = 1

  static func data(event: HookEvent, text: String, transcript: FileTranscript, date: Date = Date())
    -> Data?
  {
    guard let exported = try? JSONSerialization.jsonObject(with: transcript.json()) else {
      return nil
    }
    let body: [String: Any] = [
      "schemaVersion": schemaVersion, "event": event.rawValue, "mode": event.mode,
      "time": ISO8601DateFormatter().string(from: date),
      "durationSeconds": transcript.duration, "text": text, "transcript": exported,
    ]
    return try? JSONSerialization.data(
      withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
  }
}
