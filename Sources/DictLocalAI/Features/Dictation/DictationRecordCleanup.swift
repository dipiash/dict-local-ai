import DictApplication
import DictCore
import DictStorage
import Foundation
import Synchronization

final class DictationCleanupQueue: Sendable {
  private let url: URL
  private let ids = Mutex<[UUID]>([])

  init(url: URL = Paths.data.appendingPathComponent("dictation-cleanup.json")) {
    self.url = url
    let stored =
      (try? JSONDecoder().decode([UUID].self, from: Data(contentsOf: url))) ?? []
    ids.withLock { $0 = stored }
  }

  var pending: [UUID] { ids.withLock { $0 } }

  func add(_ id: UUID) {
    update { if !$0.contains(id) { $0.append(id) } }
  }

  func remove(_ id: UUID) {
    update { $0.removeAll { $0 == id } }
  }

  private func update(_ change: (inout [UUID]) -> Void) {
    ids.withLock { current in
      change(&current)
      if current.isEmpty {
        try? FileManager.default.removeItem(at: url)
      } else if let data = try? JSONEncoder().encode(current) {
        try? data.write(to: url, options: .atomic)
      }
    }
  }
}

@MainActor
final class DictationRecordCleanup {
  private let workflow: DictationWorkflow
  private let queue: DictationCleanupQueue
  private let deleted: @MainActor () -> Void

  init(
    workflow: DictationWorkflow, queue: DictationCleanupQueue = DictationCleanupQueue(),
    deleted: @escaping @MainActor () -> Void
  ) {
    self.workflow = workflow
    self.queue = queue
    self.deleted = deleted
  }

  func delete(_ id: UUID?) {
    if let id { attempt(id) }
    retryPending()
  }

  func interrupted(
    id: UUID?, recording: DictationRecording?, saveHistory: Bool, duration: Double
  ) -> UUID? {
    guard let id, !saveHistory else {
      workflow.interruptRecord(duration: duration)
      return id
    }
    recording?.bind(record: nil)
    delete(id)
    return nil
  }

  func retryPending() {
    for id in queue.pending { attempt(id) }
  }

  private func attempt(_ id: UUID) {
    do {
      try workflow.deleteRecord(id)
    } catch {
      guard (error as? RecordingStorageError)?.kind == .missingRecord else {
        queue.add(id)
        DiagnosticLog.shared.event(
          "dictation", "record_delete_failed", "error_type=\(type(of: error))")
        return
      }
    }
    queue.remove(id)
    deleted()
  }
}

@MainActor
final class DictationCaptureStop {
  private var task: Task<Void, Never>?

  func begin(capture: any DictationCapturing, requestID: UUID, recording: DictationRecording?) {
    task = Task {
      _ = await capture.stopAndDrain(requestID: requestID)
      recording?.close()
    }
  }

  func finished() async { await task?.value }
}
