import Darwin
import Foundation
import Synchronization

enum MCPExecutionLock {
  private static func openFileLock(_ name: String, in directory: URL, wait: Bool = false) -> Int32?
  {
    try? FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let descriptor = open(
      directory.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return nil }
    while flock(descriptor, wait ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
      if errno != EINTR {
        close(descriptor)
        return nil
      }
    }
    return descriptor
  }

  static func acquire(in directory: URL, duringProbe: () -> Void = {}) -> Int32? {
    guard let transcription = openFileLock("busy.lock", in: directory) else { return nil }
    guard let probe = openFileLock("app-active.lock", in: directory) else {
      close(transcription)
      return nil
    }
    duringProbe()
    close(probe)
    return transcription
  }

  static func release(_ descriptor: Int32) { close(descriptor) }

  final class AppHold: @unchecked Sendable {
    private struct State {
      var generation = 0
      var requested = false
      var descriptor: Int32?
    }
    private let state = Mutex(State())
    var holds: Bool { state.withLock { $0.descriptor != nil } }

    func modeChanged(active: Bool, in directory: URL, log: (String) -> Void) {
      if active {
        let generation = state.withLock { state -> Int? in
          guard !state.requested else { return nil }
          state.requested = true
          state.generation += 1
          return state.generation
        }
        guard let generation else { return }
        if let probe = openFileLock("busy.lock", in: directory) {
          close(probe)
        } else {
          log("overlap")
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
          guard let held = openFileLock("app-active.lock", in: directory, wait: true) else {
            return
          }
          let keep = state.withLock { state in
            guard state.requested, state.generation == generation else { return false }
            state.descriptor = held
            return true
          }
          if !keep { close(held) }
        }
      } else {
        let held = state.withLock { state -> Int32? in
          state.requested = false
          state.generation += 1
          defer { state.descriptor = nil }
          return state.descriptor
        }
        if let held { close(held) }
      }
    }
  }
}
