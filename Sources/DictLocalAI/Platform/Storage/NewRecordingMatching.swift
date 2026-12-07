import Foundation

final class NewRecordingMatching: @unchecked Sendable {
  private let service: any HistoryRematching
  private let owner: (any OwnerVoiceClaiming)?
  private let queue = DispatchQueue(label: "app.dictlocalai.new-recording-matching", qos: .utility)
  private let settle: @Sendable () -> Void
  private let event: @Sendable (String, String) -> Void
  private let changed: @Sendable () -> Void

  init(
    service: any HistoryRematching, owner: (any OwnerVoiceClaiming)? = nil,
    settle: @escaping @Sendable () -> Void = {},
    event: @escaping @Sendable (String, String) -> Void = { _, _ in },
    changed: @escaping @Sendable () -> Void = {}
  ) {
    self.service = service
    self.owner = owner
    self.settle = settle
    self.event = event
    self.changed = changed
  }

  func schedule(_ recording: UUID, dictation: Bool = false, done: (@Sendable () -> Void)? = nil) {
    queue.async {
      defer { done?() }
      self.settle()
      do {
        var claimed = false
        if dictation, let owner = self.owner {
          do { claimed = try owner.claimOwner(in: recording) } catch {
            self.event("new_record_owner_failed", "error_type=\(type(of: error))")
          }
          self.event("new_record_owner", "claimed=\(claimed ? 1 : 0)")
        }
        defer { if claimed { self.changed() } }
        guard try self.service.canRematch() else {
          self.event("new_record_skipped", "reason=no_profiles")
          return
        }
        let changes = try self.service.rematch(
          apply: true, recordings: [recording], isCancelled: { false }, progress: { _, _ in })
        self.event("new_record_matched", "changes=\(changes)")
        if changes > 0 && !claimed { self.changed() }
      } catch {
        self.event("new_record_failed", "error_type=\(type(of: error))")
      }
    }
  }
}
