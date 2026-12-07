import Combine
import DictStorage
import Foundation

@MainActor
final class HistoryRematchModel: ObservableObject {
  enum Phase: Equatable {
    case idle
    case previewing
    case confirming(changes: Int)
    case applying
    case done(changes: Int)
    case cancelled(written: Int)
    case failed(String)

    var savedSomething: Bool {
      switch self {
      case .done(let changes): return changes > 0
      case .cancelled(let written): return written > 0
      default: return false
      }
    }
  }

  struct Progress: Equatable {
    let done: Int
    let total: Int
  }

  final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool {
      lock.lock()
      defer { lock.unlock() }
      return flag
    }
    func cancel() {
      lock.lock()
      flag = true
      lock.unlock()
    }
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var progress: Progress?
  @Published private(set) var hasProfiles = false
  private let service: any HistoryRematchPlanning
  private let isRecording: @MainActor () -> Bool
  private var token: CancelToken?
  private var plan: HistoryReidentification.Plan?

  init(service: any HistoryRematchPlanning, isRecording: @escaping @MainActor () -> Bool) {
    self.service = service
    self.isRecording = isRecording
  }

  var isRunning: Bool { phase == .previewing || phase == .applying }

  func canStart(recording: Bool) -> Bool { hasProfiles && !isRunning && !recording }
  func canConfirm(recording: Bool) -> Bool { canStart(recording: recording) }

  func refreshAvailability() async {
    let service = service
    hasProfiles = (try? await Task.detached { try service.canRematch() }.value) ?? false
  }

  func preview() async { await run(apply: false) }

  func confirm() async {
    guard case .confirming = phase, plan != nil else { return }
    await run(apply: true)
  }

  func cancel() { token?.cancel() }

  func dismiss() {
    guard !isRunning else { return }
    plan = nil
    phase = .idle
    progress = nil
  }

  private func run(apply: Bool) async {
    guard canStart(recording: isRecording()) else { return }
    let saved = plan
    if apply, saved == nil { return }
    phase = apply ? .applying : .previewing
    progress = nil
    let token = CancelToken()
    self.token = token
    let service = service
    let report: @Sendable (Int, Int) -> Void = { [weak self] done, total in
      Task { @MainActor in self?.report(done: done, total: total) }
    }
    let result: Result<(plan: HistoryReidentification.Plan?, changes: Int), Error> =
      await Task.detached {
        Result {
          if let saved, apply {
            let changes = try service.apply(
              saved, isCancelled: { token.isCancelled }, progress: report)
            return (nil, changes)
          }
          let found = try service.plan(isCancelled: { token.isCancelled }, progress: report)
          return (found, found.changes)
        }
      }.value
    self.token = nil
    progress = nil
    plan = nil
    let event = apply ? "apply" : "preview"
    switch result {
    case .success(let outcome):
      plan = outcome.plan
      phase = apply ? .done(changes: outcome.changes) : .confirming(changes: outcome.changes)
      DiagnosticLog.shared.event(
        "people-rematch", "\(event)_finished", "changes=\(outcome.changes)")
    case .failure(let error):
      let written = (error as? HistoryReidentification.Cancelled)?.written
      if written != nil || error is CancellationError {
        phase = .cancelled(written: written ?? 0)
        DiagnosticLog.shared.event(
          "people-rematch", "\(event)_cancelled", "written=\(written ?? 0)")
      } else {
        phase = .failed(Self.message(for: error))
        DiagnosticLog.shared.event(
          "people-rematch", "\(event)_failed", "error_type=\(type(of: error))")
      }
    }
    if apply, phase.savedSomething {
      NotificationCenter.default.post(name: .recordingStoreDidChange, object: nil)
      NotificationCenter.default.post(name: .speakerSuggestionsDidChange, object: nil)
    }
  }

  private func report(done: Int, total: Int) {
    guard isRunning else { return }
    progress = Progress(done: done, total: total)
  }

  static func message(for error: Error) -> String {
    if let failure = error as? HistoryReidentification.Failure {
      switch failure {
      case .deletionUnfinished: return L10n.text("people.error-purge-pending")
      case .inputChanged: return L10n.text("people.rematch-changed")
      }
    }
    return PeopleModel.message(for: error)
  }
}
