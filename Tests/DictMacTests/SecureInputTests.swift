import AppKit
import Carbon
import XCTest

@testable import DictLocalAI

private final class FakeSecureInput: @unchecked Sendable {
  private let lock = NSLock()
  private var enabled = false
  private var pid: Int32?

  func set(_ enabled: Bool, pid: Int32? = nil) {
    lock.lock()
    self.enabled = enabled
    self.pid = pid
    lock.unlock()
  }

  var probe: SecureInputProbe {
    SecureInputProbe(
      isEnabled: { [self] in
        lock.lock()
        defer { lock.unlock() }
        return enabled
      },
      holderPID: { [self] in
        lock.lock()
        defer { lock.unlock() }
        return pid
      })
  }
}

private final class ActionLog: @unchecked Sendable {
  private let lock = NSLock()
  private var list: [ShortcutAction] = []
  var all: [ShortcutAction] {
    lock.lock()
    defer { lock.unlock() }
    return list
  }
  func add(_ action: ShortcutAction) {
    lock.lock()
    list.append(action)
    lock.unlock()
  }
}

final class SecureInputTests: IsolatedTestCase {
  func testMonitorReportsOnlyChanges() {
    let fake = FakeSecureInput()
    var monitor = SecureInputMonitor(probe: fake.probe)
    XCTAssertNil(monitor.poll(), "inactive at start is not a change")
    fake.set(true, pid: 4242)
    XCTAssertEqual(monitor.poll(), SecureInputStatus(active: true, holderPID: 4242))
    XCTAssertNil(monitor.poll())
    fake.set(false)
    XCTAssertEqual(monitor.poll(), .inactive)
    XCTAssertNil(monitor.poll())
  }

  func testMonitorKeepsActiveWhenSystemHidesHolder() {
    let fake = FakeSecureInput()
    var monitor = SecureInputMonitor(probe: fake.probe)
    fake.set(true, pid: nil)
    XCTAssertEqual(monitor.poll(), SecureInputStatus(active: true, holderPID: nil))
  }

  func testLogFieldsHaveStateAndPidOnly() {
    XCTAssertEqual(SecureInputStatus.inactive.logFields, "secure_input=inactive")
    XCTAssertEqual(
      SecureInputStatus(active: true, holderPID: 7).logFields,
      "secure_input=active reported_pid=7")
    XCTAssertEqual(
      SecureInputStatus(active: true, holderPID: nil).logFields, "secure_input=active")
  }

  func testStatusSeparatesAccessibilityTapAndSecureInput() {
    func status(
      _ ax: Bool, _ running: Bool, _ enabled: Bool, _ secure: Bool
    ) -> HotkeyStatus {
      HotkeyStatus.classify(
        accessibility: ax, tapRunning: running, tapEnabled: enabled, secureInput: secure)
    }
    XCTAssertEqual(status(false, true, true, false), .accessibilityMissing)
    XCTAssertEqual(status(false, false, false, true), .accessibilityMissing)
    XCTAssertEqual(status(true, false, false, false), .tapStopped)
    XCTAssertEqual(status(true, true, false, false), .tapDisabled)
    XCTAssertEqual(status(true, true, false, true), .tapDisabled)
    XCTAssertEqual(status(true, true, true, true), .secureInput)
    XCTAssertEqual(status(true, true, true, false), .ready)
  }

  func testSecureInputFinishesHeldRecordingOnce() async {
    let log = ActionLog()
    let decider = ShortcutStateMachine(holdDelay: 0.02)
    decider.setActionHandler { log.add($0) }
    decider.configure { $0.hold = Shortcut(key: 63, modifiers: 0, label: "Fn") }
    _ = decider.handle(
      ShortcutEvent(type: .flagsChanged, key: 63, flags: .maskSecondaryFn, isRepeat: false))
    try? await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertEqual(log.all, [.start])
    decider.releaseHidden()
    decider.releaseHidden()
    XCTAssertEqual(log.all, [.start, .finishWithoutPaste])
  }

  func testSecureInputBeforeHoldDelayLeavesNoStart() async {
    let log = ActionLog()
    let decider = ShortcutStateMachine(holdDelay: 0.1)
    decider.setActionHandler { log.add($0) }
    decider.configure { $0.hold = Shortcut(key: 63, modifiers: 0, label: "Fn") }
    _ = decider.handle(
      ShortcutEvent(type: .flagsChanged, key: 63, flags: .maskSecondaryFn, isRepeat: false))
    decider.releaseHidden()
    try? await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(log.all, [], "the pending hold must not start after Secure Input")
  }

  func testHoldWorksAgainAfterSecureInputEnds() async {
    let log = ActionLog()
    let decider = ShortcutStateMachine(holdDelay: 0.02)
    decider.setActionHandler { log.add($0) }
    decider.configure { $0.hold = Shortcut(key: 63, modifiers: 0, label: "Fn") }
    let press = ShortcutEvent(
      type: .flagsChanged, key: 63, flags: .maskSecondaryFn, isRepeat: false)
    let release = ShortcutEvent(type: .flagsChanged, key: 63, flags: [], isRepeat: false)
    _ = decider.handle(press)
    try? await Task.sleep(nanoseconds: 200_000_000)
    decider.releaseHidden()
    XCTAssertTrue(decider.handle(press))
    try? await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertTrue(decider.handle(release))
    XCTAssertEqual(log.all, [.start, .finishWithoutPaste, .start, .finish])
  }

  @MainActor
  func testHotkeysPollReleasesHoldAndTracksStatus() async {
    let fake = FakeSecureInput()
    let keys = Hotkeys(secureInput: fake.probe, tapDriver: .inert)
    keys.hold = Shortcut(key: 63, modifiers: 0, label: "Fn")
    let started = expectation(description: "hold starts")
    let finished = expectation(description: "Secure Input ends the hold")
    keys.onStart = { started.fulfill() }
    keys.onFinishWithoutPaste = { finished.fulfill() }
    keys.onFinish = { XCTFail("a hidden release must not use the pasting finish") }
    let press = CGEvent(keyboardEventSource: nil, virtualKey: 63, keyDown: true)!
    press.flags = .maskSecondaryFn
    _ = keys.handle(.flagsChanged, press)
    await fulfillment(of: [started], timeout: 1)
    keys.pollSecureInput()
    XCTAssertFalse(keys.secureInputStatus.active)
    fake.set(true, pid: 99)
    keys.pollSecureInput()
    await fulfillment(of: [finished], timeout: 1)
    XCTAssertEqual(keys.secureInputStatus, SecureInputStatus(active: true, holderPID: 99))
    fake.set(false)
    keys.pollSecureInput()
    XCTAssertEqual(keys.secureInputStatus, .inactive)
    keys.reset()
  }

  func testHandsFreeAfterHoldIsNotFinishedBySecureInput() async {
    let log = ActionLog()
    let decider = ShortcutStateMachine(holdDelay: 0.02, toggleDelay: 0.02)
    let started = expectation(description: "hold starts")
    let toggled = expectation(description: "hands-free starts")
    decider.setActionHandler { action in
      log.add(action)
      if action == .start { started.fulfill() }
      if action == .toggle { toggled.fulfill() }
    }
    decider.configure { $0.hold = Shortcut(key: 63, modifiers: 0, label: "Fn") }
    _ = decider.handle(
      ShortcutEvent(type: .flagsChanged, key: 63, flags: .maskSecondaryFn, isRepeat: false))
    await fulfillment(of: [started], timeout: 5)
    _ = decider.handle(
      ShortcutEvent(type: .keyDown, key: 49, flags: .maskSecondaryFn, isRepeat: false))
    await fulfillment(of: [toggled], timeout: 5)
    XCTAssertEqual(log.all, [.start, .toggle])
    decider.releaseHidden()
    XCTAssertEqual(log.all, [.start, .toggle], "hands-free recording must stay open")
  }

  func testHoldModeFollowsEveryPathToHandsFree() {
    var mode = HoldRecordingMode()
    XCTAssertFalse(mode.endsOnRelease)
    mode.started(handsFree: false)
    XCTAssertTrue(mode.endsOnRelease)
    mode.switchedToHandsFree()
    XCTAssertFalse(mode.endsOnRelease)
    mode.started(handsFree: true)
    XCTAssertFalse(mode.endsOnRelease)
    mode.started(handsFree: false)
    XCTAssertTrue(mode.endsOnRelease)
  }

  func testReleaseHiddenCancelsPendingToggleAndNextPressWorks() async {
    let log = ActionLog()
    let decider = ShortcutStateMachine(holdDelay: 0.02, toggleDelay: 0.2)
    decider.setActionHandler { log.add($0) }
    decider.configure { $0.hold = Shortcut(key: 63, modifiers: 0, label: "Fn") }
    let toggle = ShortcutEvent(
      type: .keyDown, key: 49, flags: .maskSecondaryFn, isRepeat: false)
    _ = decider.handle(toggle)
    decider.releaseHidden()
    try? await Task.sleep(nanoseconds: 400_000_000)
    XCTAssertEqual(log.all, [], "a hidden release must not start hands-free later")
    XCTAssertTrue(decider.handle(toggle))
    try? await Task.sleep(nanoseconds: 400_000_000)
    XCTAssertEqual(log.all, [.toggle])
  }

  func testPasteGateBlocksWhenSecureInputIsOn() {
    XCTAssertTrue(PasteGate.allows(insertionAllowed: true, secureInputActive: false))
    XCTAssertFalse(PasteGate.allows(insertionAllowed: true, secureInputActive: true))
    XCTAssertFalse(PasteGate.allows(insertionAllowed: false, secureInputActive: false))
    XCTAssertFalse(PasteGate.allows(insertionAllowed: false, secureInputActive: true))
  }

  @MainActor
  func testHotkeysReadSecureInputFreshBeforePaste() {
    let fake = FakeSecureInput()
    let keys = Hotkeys(secureInput: fake.probe, tapDriver: .inert)
    XCTAssertFalse(keys.secureInputIsOnNow())
    fake.set(true)
    XCTAssertTrue(keys.secureInputIsOnNow())
    XCTAssertFalse(keys.secureInputStatus.active)
    fake.set(false)
    XCTAssertFalse(keys.secureInputIsOnNow())
  }

  @MainActor
  private func fakeTapDriver(enabled: Box<Bool>) -> ShortcutEventTapDriver {
    ShortcutEventTapDriver(
      create: { _ in CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, nil, nil) },
      setEnabled: { _, on in enabled.value = on },
      isEnabled: { _ in enabled.value })
  }

  @MainActor
  func testRefreshPermissionsReportsWhyShortcutsAreDown() {
    let secure = FakeSecureInput()
    let accessibility = Box<Bool>(true)
    let tapEnabled = Box<Bool>(false)
    let keys = Hotkeys(
      secureInput: secure.probe, accessibility: { accessibility.value },
      tapDriver: fakeTapDriver(enabled: tapEnabled))
    let services = AppServices(hotkeys: keys)
    services.refreshPermissions()
    XCTAssertEqual(services.hotkeyStatus, .ready)
    XCTAssertTrue(services.hotkeysReady)
    secure.set(true)
    services.refreshPermissions()
    XCTAssertEqual(services.hotkeyStatus, .secureInput)
    XCTAssertTrue(services.secureInputActive)
    secure.set(false)
    tapEnabled.value = false
    services.refreshPermissions()
    XCTAssertEqual(services.hotkeyStatus, .tapDisabled)
    XCTAssertFalse(services.hotkeysReady)
    accessibility.value = false
    services.refreshPermissions()
    XCTAssertEqual(services.hotkeyStatus, .accessibilityMissing)
    accessibility.value = true
    keys.shutdown()
    services.refreshPermissions()
    XCTAssertEqual(services.hotkeyStatus, .tapStopped)
    XCTAssertFalse(services.secureInputActive)
    keys.shutdown()
  }

  @MainActor
  func testExplicitRefreshProbesAccessibilityWhileStablePollingUsesCache() {
    let secure = FakeSecureInput()
    let accessibility = Box(true)
    let probes = Box(0)
    let tapEnabled = Box(false)
    let keys = Hotkeys(
      secureInput: secure.probe,
      accessibility: {
        probes.value += 1
        return accessibility.value
      },
      tapDriver: fakeTapDriver(enabled: tapEnabled))
    let services = AppServices(hotkeys: keys)
    services.refreshPermissions()
    XCTAssertEqual(probes.value, 1)
    XCTAssertEqual(services.hotkeyStatus, .ready)

    accessibility.value = false
    services.refreshPermissions(force: false)
    XCTAssertEqual(probes.value, 1)
    XCTAssertEqual(services.hotkeyStatus, .ready)

    services.refreshPermissions()
    XCTAssertEqual(probes.value, 2)
    XCTAssertEqual(services.hotkeyStatus, .accessibilityMissing)
    keys.shutdown()
  }

  func testSystemProbeAnswersWithoutChangingState() {
    let before = IsSecureEventInputEnabled()
    _ = SecureInputProbe.system.isEnabled()
    _ = SecureInputProbe.system.holderPID()
    XCTAssertEqual(IsSecureEventInputEnabled(), before)
  }

  func testLiveDetectorSeesOwnSecureInputAndLeavesItOff() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["DICT_LIVE_SECURE_INPUT"] == "1",
      "UNVERIFIED: opt-in live test")
    try XCTSkipIf(IsSecureEventInputEnabled(), "another process already holds Secure Input")
    let enableStatus = EnableSecureEventInput()
    guard enableStatus == noErr else {
      XCTFail("EnableSecureEventInput failed with \(enableStatus)")
      return
    }
    var enabled = true
    defer {
      if enabled { XCTAssertEqual(DisableSecureEventInput(), noErr) }
    }
    var monitor = SecureInputMonitor()
    XCTAssertEqual(monitor.poll()?.active, true)
    let disabledStatus = DisableSecureEventInput()
    XCTAssertEqual(disabledStatus, noErr)
    if disabledStatus == noErr { enabled = false }
    XCTAssertEqual(monitor.poll(), .inactive)
    XCTAssertFalse(IsSecureEventInputEnabled(), "Secure Input must be off after the test")
  }

  func testDisabledTapIsReenabledAndStateIsReset() throws {
    let enabled = Box<Bool>(false)
    let disabledCalls = Box<Int>(0)
    let driver = ShortcutEventTapDriver(
      create: { _ in CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, nil, nil) },
      setEnabled: { _, on in enabled.value = on },
      isEnabled: { _ in enabled.value })
    let tap = ShortcutEventTap(
      decide: { _, _ in false }, disabled: { disabledCalls.value += 1 }, driver: driver)
    XCTAssertTrue(tap.start())
    let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
    for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
      enabled.value = false
      XCTAssertFalse(tap.isEnabled)
      XCTAssertNotNil(tap.callback(type, event))
      XCTAssertTrue(tap.isEnabled, "tap should be enabled again after \(type)")
    }
    XCTAssertEqual(disabledCalls.value, 2)
    tap.stop()
  }
}

private final class Box<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: T
  init(_ value: T) { stored = value }
  var value: T {
    get {
      lock.lock()
      defer { lock.unlock() }
      return stored
    }
    set {
      lock.lock()
      stored = newValue
      lock.unlock()
    }
  }
}
