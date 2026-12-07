import Foundation
import Synchronization

enum QuitCompletionWaiter {
  static let defaultLimit: TimeInterval = 10

  static func waitForCompletion(
    limit: TimeInterval = defaultLimit, work: @escaping @Sendable () -> Void
  )
    -> Bool
  {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      work()
      done.signal()
    }
    return done.wait(timeout: .now() + limit) == .success
  }

  static func run(
    limit: TimeInterval = defaultLimit, work: @escaping @Sendable () -> Void,
    completion: @escaping @Sendable (_ timedOut: Bool) -> Void
  ) {
    let completionDelivered = Mutex(false)
    func answer(_ timedOut: Bool) {
      let first = completionDelivered.withLock { done -> Bool in
        defer { done = true }
        return !done
      }
      if first { DispatchQueue.main.async { completion(timedOut) } }
    }
    DispatchQueue.global(qos: .userInitiated).async {
      work()
      answer(false)
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit) {
      answer(true)
    }
  }
}
