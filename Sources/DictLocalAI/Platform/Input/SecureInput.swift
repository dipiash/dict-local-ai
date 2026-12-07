import Carbon
import CoreGraphics

struct SecureInputProbe: Sendable {
  var isEnabled: @Sendable () -> Bool
  var holderPID: @Sendable () -> Int32?

  static let system = SecureInputProbe(
    isEnabled: { IsSecureEventInputEnabled() },
    holderPID: {
      let session = CGSessionCopyCurrentDictionary() as? [String: Any]
      return (session?["kCGSSessionSecureInputPID"] as? Int).map { Int32(truncatingIfNeeded: $0) }
    })
}

struct SecureInputStatus: Equatable, Sendable {
  var active: Bool
  var holderPID: Int32?

  static let inactive = SecureInputStatus(active: false, holderPID: nil)

  var logFields: String {
    guard active else { return "secure_input=inactive" }
    return holderPID.map { "secure_input=active reported_pid=\($0)" } ?? "secure_input=active"
  }
}

struct SecureInputMonitor {
  private let probe: SecureInputProbe
  private(set) var status = SecureInputStatus.inactive

  init(probe: SecureInputProbe = .system) { self.probe = probe }

  mutating func poll() -> SecureInputStatus? {
    let now =
      probe.isEnabled()
      ? SecureInputStatus(active: true, holderPID: probe.holderPID()) : .inactive
    guard now != status else { return nil }
    status = now
    return now
  }
}

struct HoldRecordingMode {
  private(set) var endsOnRelease = false

  mutating func started(handsFree: Bool) { endsOnRelease = !handsFree }
  mutating func switchedToHandsFree() { endsOnRelease = false }
}

enum PasteGate {
  static func allows(insertionAllowed: Bool, secureInputActive: Bool) -> Bool {
    insertionAllowed && !secureInputActive
  }
}

enum HotkeyStatus: Equatable, Sendable {
  case ready, accessibilityMissing, tapStopped, tapDisabled, secureInput

  static func classify(
    accessibility: Bool, tapRunning: Bool, tapEnabled: Bool, secureInput: Bool
  ) -> HotkeyStatus {
    if !accessibility { return .accessibilityMissing }
    if !tapRunning { return .tapStopped }
    if !tapEnabled { return .tapDisabled }
    return secureInput ? .secureInput : .ready
  }

  var logValue: String {
    switch self {
    case .ready: return "ready"
    case .accessibilityMissing: return "accessibility_missing"
    case .tapStopped: return "tap_stopped"
    case .tapDisabled: return "tap_disabled"
    case .secureInput: return "secure_input"
    }
  }
}
