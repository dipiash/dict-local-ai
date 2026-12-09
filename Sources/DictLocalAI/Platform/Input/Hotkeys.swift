import AppKit

@MainActor
final class Hotkeys {
  var hold = Shortcut.hold {
    didSet { decider.configure { $0.hold = hold } }
  }
  var toggle = Shortcut.toggle {
    didSet { decider.configure { $0.toggle = toggle } }
  }
  var enabled = true {
    didSet { decider.configure { $0.enabled = enabled } }
  }
  var capturing = false {
    didSet { decider.configure { $0.capturing = capturing } }
  }
  var isApplicationActive: () -> Bool = { NSApp?.isActive == true }
  var isBusy: () -> Bool = { false }
  var onStart: () -> Void = {}
  var onFinish: () -> Void = {}
  var onFinishWithoutPaste: () -> Void = {}
  var onToggle: () -> Void = {}
  var onCancel: () -> Void = {}
  var onUnavailable: () -> Void = {}
  private let decider = ShortcutStateMachine()
  private var tap: ShortcutEventTap?
  private var observers: [NSObjectProtocol] = []
  private var secureInput: SecureInputMonitor
  private let secureProbe: SecureInputProbe
  private let accessibility: () -> Bool
  private let tapDriver: ShortcutEventTapDriver

  init(
    secureInput: SecureInputProbe = .system,
    accessibility: @escaping () -> Bool = { AXIsProcessTrusted() },
    tapDriver: ShortcutEventTapDriver
  ) {
    self.secureInput = SecureInputMonitor(probe: secureInput)
    self.secureProbe = secureInput
    self.accessibility = accessibility
    self.tapDriver = tapDriver
    decider.setQueuedActionHandler { [weak self, decider] action, token in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          if let token, !decider.acceptQueuedActivation(token) { return }
          self?.perform(action)
        }
      }
    }
    // Publish both values from the main thread to avoid callbacks from the event tap into the app.
    for name in [
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
    ] {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
          [weak self] _ in
          MainActor.assumeIsolated { self?.updateShortcutAppFocus() }
        })
    }
    updateShortcutAppFocus()
  }

  func accessibilityGranted() -> Bool { accessibility() }

  var isInstalled: Bool { isInstalled(accessibilityGranted: accessibility()) }

  func isInstalled(accessibilityGranted: Bool) -> Bool {
    accessibilityGranted && (tap?.isEnabled ?? false)
  }

  var secureInputStatus: SecureInputStatus { secureInput.status }

  var status: HotkeyStatus { status(accessibilityGranted: accessibility()) }

  func status(accessibilityGranted: Bool) -> HotkeyStatus {
    HotkeyStatus.classify(
      accessibility: accessibilityGranted, tapRunning: tap?.isRunning ?? false,
      tapEnabled: tap?.isEnabled ?? false, secureInput: secureInput.status.active)
  }

  func secureInputIsOnNow() -> Bool { secureProbe.isEnabled() }

  func pollSecureInput() {
    guard let changed = secureInput.poll() else { return }
    DiagnosticLog.shared.event("hotkeys", "secure_input_changed", changed.logFields)
    if changed.active { decider.releaseHidden() }
  }

  func updateShortcutAvailability() {
    let busy = isBusy()
    decider.configure { $0.busy = busy }
  }

  func updateShortcutAppFocus() {
    let active = isApplicationActive()
    decider.configure { $0.applicationActive = active }
  }

  @discardableResult func install() -> Bool {
    install(accessibilityGranted: accessibility())
  }

  @discardableResult func install(accessibilityGranted: Bool) -> Bool {
    guard accessibilityGranted else {
      shutdown()
      return false
    }
    if let tap, !tap.isValid { shutdown() }
    if let tap { return tap.enable() }
    let created = ShortcutEventTap(
      decide: { [decider] type, event in decider.handle(ShortcutEvent(type, event)) },
      disabled: { [decider] in decider.tapDisabled() }, driver: tapDriver)
    let enabled = created.start()
    if created.isRunning { tap = created }
    return enabled
  }
  func reset() {
    decider.reset()
  }
  func shutdown() {
    tap?.stop()
    tap = nil
    reset()
  }
  /// Runs the decision for one event on the calling thread.
  func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
    updateShortcutAvailability()
    updateShortcutAppFocus()
    return decider.handle(ShortcutEvent(type, event))
  }
  private func perform(_ action: ShortcutAction) {
    switch action {
    case .start: onStart()
    case .finish: onFinish()
    case .finishWithoutPaste: onFinishWithoutPaste()
    case .toggle: onToggle()
    case .cancel: onCancel()
    case .unavailable: onUnavailable()
    }
  }
}
