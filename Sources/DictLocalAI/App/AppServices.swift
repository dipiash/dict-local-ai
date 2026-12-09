import AVFoundation
import Combine
import DictApplication
import DictCore

@MainActor
final class AppServices: ObservableObject {
  private static let peopleService = PeopleService.live()
  let speakerLinks = SpeakerLinksModel(service: AppServices.peopleService)
  private let newRecordingMatching = NewRecordingMatching(
    service: AppServices.peopleService, owner: AppServices.peopleService,
    settle: { MeetingJournal.writer.sync {} },
    event: { DiagnosticLog.shared.event("speaker-match", $0, $1) },
    changed: {
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: .recordingStoreDidChange, object: nil)
        NotificationCenter.default.post(name: .speakerSuggestionsDidChange, object: nil)
      }
    })
  let people = PeopleModel(service: AppServices.peopleService)
  private var namingSubscription: AnyCancellable?
  lazy var rematch = HistoryRematchModel(
    service: AppServices.peopleService, isRecording: { [modes] in modes.active != nil })
  lazy var sampleImport: VoiceSampleImportModel = {
    let people = people
    return VoiceSampleImportModel(
      saver: AppServices.peopleService, makeAnalyzer: { try VoiceSampleAnalyzer.live() },
      onSaved: { await people.reload() })
  }()
  lazy var historySamples: HistoryVoiceSampleModel = {
    let people = people
    return HistoryVoiceSampleModel(
      saver: AppServices.peopleService, makeAnalyzer: { try VoiceSampleAnalyzer.live() },
      onSaved: { await people.reload() })
  }()
  let preferences = Preferences(storage: PreferencesFactory.make())
  let history = HistoryStore(
    history: RecordingHistory(repository: { try RecordingDatabase.require() }))
  let hotkeys: Hotkeys

  init(hotkeys: Hotkeys = Hotkeys(tapDriver: .system)) {
    self.hotkeys = hotkeys
    modes.didChange = { [weak self] in
      guard let self else { return }
      let active = self.modes.active != nil
      self.recordingActive = active
      self.mcpLock.modeChanged(active: active, in: Paths.data) {
        DiagnosticLog.shared.event("mcp", $0)
      }
      if !active {
        Task { @MainActor [weak self] in
          self?.startPendingModelRestore()
          self?.files.resume()
        }
      }
    }
    let service = Self.peopleService
    recognizer.ownerVoiceProvider.withLock { $0 = { service.ownerVoiceReference() } }
    service.automaticNaming.withLock { $0 = preferences.nameSpeakersAutomatically }
    namingSubscription = preferences.$nameSpeakersAutomatically.dropFirst().sink { value in
      service.automaticNaming.withLock { $0 = value }
    }
  }
  let modes = ModeCoordinator()
  private let mcpLock = MCPExecutionLock.AppHold()
  @Published private(set) var recordingActive = false
  private let recognizer = RecognitionService()
  @Published private(set) var ready = false
  @Published private(set) var speakerModelsReady = false
  @Published private(set) var voiceModelsReady = false
  @Published private(set) var installingModel: ManagedModel?
  @Published private(set) var installing = false
  @Published private(set) var setupMessage = L10n.text("models.manage-models-in-the-models")
  @Published private(set) var progress: Double?
  @Published private(set) var router = AppRouter()
  @Published private(set) var sidebarToggleRequest = 0
  func requestSidebarToggle() { sidebarToggleRequest &+= 1 }
  private var pendingNavigationSource: UsageTelemetry.Source = .sidebar

  func openWorkspace(_ section: WorkspaceSection, source: UsageTelemetry.Source = .internalAction) {
    if source != .sidebar {
      UsageTelemetry.navigationRequested(to: section, source: source)
    }
    var next = router
    let decision = next.request(section, historyHasUnsavedEdits: history.draftDirty)
    if next != router { router = next }
    if decision == .confirmationRequired {
      pendingNavigationSource = source
      DiagnosticLog.shared.event("history-ui", "navigation_blocked_unsaved")
      return
    }
    logNavigation(decision, source: source)
  }

  func reopenWorkspace(source: UsageTelemetry.Source = .dock) {
    var next = router
    let decision = next.reopen()
    if next != router { router = next }
    logNavigation(decision, source: source)
  }

  func closeWorkspace() {
    guard router.isOpen else { return }
    router.close()
  }

  func cancelPendingNavigation() {
    guard router.pendingSection != nil else { return }
    router.cancelPending()
  }

  func resolvePendingNavigation(save: Bool) {
    guard let requested = router.pendingSection else { return }
    if save {
      guard history.saveDraft() else { return }
    } else {
      history.discardDraft()
    }
    if pendingNavigationSource != .sidebar {
      UsageTelemetry.navigationRequested(to: requested, source: pendingNavigationSource)
    }
    guard let decision = router.confirmPending() else { return }
    logNavigation(decision, source: pendingNavigationSource)
  }

  private func logNavigation(_ decision: AppRouter.Decision, source: UsageTelemetry.Source) {
    guard case .navigated(let from, let to) = decision else { return }
    UsageTelemetry.navigate(from: from, to: to, source: source, changed: from != to)
  }

  @Published var hotkeysReady = false
  @Published private(set) var hotkeyStatus = HotkeyStatus.tapStopped
  @Published private(set) var secureInputActive = false
  @Published private(set) var microphoneStatus = SystemPermissions.microphone
  @Published private(set) var accessibilityGranted = SystemPermissions.accessibility
  @Published private(set) var accessibilityRequested = false
  @Published private(set) var inputMonitoringRequested = false
  @Published private(set) var inputMonitoringGranted = SystemPermissions.inputMonitoring
  lazy var hooks: HookService = {
    let service = HookService.make(isEnabled: { [preferences] in preferences.hooksEnabled })
    hookSubscriptions.insert(service.follow(preferences.$hooksEnabled.dropFirst()))
    return service
  }()
  private var hookSubscriptions = Set<AnyCancellable>()
  lazy var dictation: DictationSession = {
    let session = DictationSession(
      preferences: preferences, hotkeys: hotkeys, recognizer: recognizer,
      makeAudio: AudioCapture.init(onInterruption:),
      workflow: DictationWorkflow(
        modes: modes, writer: { try RecordingDatabase.require() },
        journal: MeetingJournal(category: .dictation)),
      historySaved: history.didSaveHistory,
      historySaveFailed: { [history] in history.reportSaveFailure($0, category: .dictation) },
      matchSaved: { [newRecordingMatching] in newRecordingMatching.schedule($0, dictation: true) })
    session.ready = { [weak self] in self?.ready == true }
    session.hooks = hooks
    history.activeDictationID = { [weak session] in session?.recordID }
    session.onBlockedByFile = { [weak self] in self?.files.dictationWanted() }
    session.onRecordingStarted = { [weak self] in self?.files.dictationRecordingStarted() }
    return session
  }()
  lazy var files: FileTranscriptionSession = {
    let session = FileTranscriptionSession(
      recognizer: recognizer,
      workflow: FileTranscriptionWorkflow(
        modes: modes, writer: { try RecordingDatabase.require() }),
      preferences: preferences,
      historySaved: history.didSaveHistory,
      historySaveFailed: { [history] in history.reportSaveFailure($0, category: .file) },
      inspectDuration: AudioFileReader.inspectDuration,
      ready: { [weak self] in self?.ready == true },
      speakerModelsReady: { [weak self] in self?.speakerModelsReady == true },
      matchSaved: { [newRecordingMatching] in newRecordingMatching.schedule($0) },
      loadRecord: { try RecordingDatabase.require().load($0) })
    session.hooks = hooks
    return session
  }()
  lazy var meeting: MeetingSession = {
    let session = MeetingSession(
      recognizer: recognizer, preferences: preferences,
      workflow: MeetingWorkflow(modes: modes, journal: MeetingJournal()),
      makeCapture: { MeetingAudioCapture() },
      ready: { [weak self] in self?.ready == true && self?.speakerModelsReady == true },
      matchSaved: { [newRecordingMatching] in newRecordingMatching.schedule($0) })
    session.hooks = hooks
    return session
  }()

  private var lastHotkeyInstallAttempt: TimeInterval = -.infinity
  private var didLogInitialPermissions = false
  private var permissionRefreshPolicy = PermissionRefreshPolicy()

  private func reportProgress(_ value: Double?, _ message: String) {
    progress = value
    setupMessage = message
  }

  private var restoring = false
  private var restoreQueue = ModelRestoreQueue()
  private var restoreTask: Task<Void, Never>?
  private var modelShutdown = false
  private lazy var installs: ModelInstallScheduler = ModelInstallScheduler(
    install: { [weak self] in await self?.performInstall($0) ?? false },
    voiceReady: { [weak self] in self?.voiceModelsReady == true },
    didChange: { [weak self] in
      guard let self else { return }
      installing = installs.running || restoring
      if !installs.running {
        installingModel = nil
        startPendingModelRestore()
      }
      objectWillChange.send()
    })

  private lazy var modelSetup = ModelSetup(
    environment: HuggingFaceModelEnvironment(recognizer: recognizer))

  func modelRevision(_ kind: ManagedModel) -> String? {
    HuggingFaceModels.read(kind)?.revision
  }

  func restoreModels() {
    restoreQueue.requestStartup()
    startPendingModelRestore()
  }

  func requestSpeakerModels() {
    guard !modelShutdown, !speakerModelsReady else { return }
    restoreQueue.requestSpeakerModels()
    startPendingModelRestore()
  }

  private func startPendingModelRestore() {
    guard !modelShutdown, !restoring, !installs.running, modes.active == nil,
      restoreQueue.hasPending
    else { return }
    restoring = true
    installing = true
    restoreTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.restoring = false
        self.installing = self.installs.running
        self.restoreTask = nil
      }
      while !Task.isCancelled, self.modes.active == nil,
        let kind = self.restoreQueue.takeNext()
      {
        if self.isModelReady(kind) { continue }
        await self.modelSetup.restore([kind]) { kind, event in
          switch event {
          case .checking:
            self.reportProgress(nil, L10n.text("models.checking-local-files", kind.title))
          case .invalidReceipt:
            DiagnosticLog.shared.event(
              "models", "receipt_verification_failed", "model=\(kind.rawValue)")
          case .loaded:
            self.markModelReady(kind)
            DiagnosticLog.shared.event("models", "restored", "model=\(kind.rawValue)")
          case .failed(let error):
            DiagnosticLog.shared.event(
              "models", "restore_failed", "model=\(kind.rawValue) error_type=\(type(of: error))")
          }
        }
      }
      self.reportProgress(
        nil,
        L10n.text(
          "models.local-status",
          L10n.text(self.ready ? "common.ready" : "common.not-ready"),
          L10n.text(self.speakerModelsReady ? "common.ready" : "common.not-ready"))
          + (self.ready && (self.speakerModelsReady || !self.restoreQueue.speakerRequested)
            ? "" : " " + L10n.text("models.install-or-reinstall-models-in")))
    }
  }

  private func isModelReady(_ kind: ManagedModel) -> Bool {
    switch kind {
    case .ultra: ready
    case .nemotron: speakerModelsReady
    case .voice: voiceModelsReady
    }
  }

  func installModel(_ kind: ManagedModel) {
    guard canInstall(kind) else { return }
    installs.start(kind)
  }

  func canInstall(_ kind: ManagedModel) -> Bool {
    !modelShutdown && modes.active == nil && !restoring && installs.canStart(kind)
  }

  private func performInstall(_ kind: ManagedModel) async -> Bool {
    installingModel = kind
    progress = 0
    do {
      let revision = try await modelSetup.install(kind) { [weak self] event in
        guard let self, self.installingModel == kind else { return }
        switch event {
        case .revision(let revision):
          self.reportProgress(0, "\(kind.title): Hugging Face \(revision.prefix(12))…")
        case .downloading(let fraction, let title):
          guard let previous = self.progress, let fraction, fraction >= previous else { return }
          self.reportProgress(fraction, "\(title) — \(Int(fraction * 100))%")
        case .checking:
          self.reportProgress(
            nil, L10n.text("models.checking-and-loading-local-files", kind.title))
        }
      }
      markModelReady(kind)
      DiagnosticLog.shared.event("models", "installed", "model=\(kind.rawValue) sha=\(revision)")
      reportProgress(1, L10n.text("models.is-installed-you-can-use", kind.title))
      return true
    } catch  where error is CancellationError || Task.isCancelled {
      DiagnosticLog.shared.event("models", "installation_cancelled", "model=\(kind.rawValue)")
      return false
    } catch {
      DiagnosticLog.shared.event(
        "models", "installation_failed", "model=\(kind.rawValue) error_type=\(type(of: error))")
      reportProgress(nil, L10n.text("models.installation-error", kind.title, L10n.error(error)))
      return false
    }
  }

  private func markModelReady(_ kind: ManagedModel) {
    switch kind {
    case .ultra: ready = true
    case .nemotron: speakerModelsReady = true
    case .voice: voiceModelsReady = true
    }
  }

  func requestMicrophone() {
    guard SystemPermissions.microphone == .notDetermined else {
      openPrivacy("Privacy_Microphone")
      refreshPermissions()
      return
    }
    Task {
      await SystemPermissions.requestMicrophone()
      refreshPermissions()
    }
  }
  func requestAccessibility() {
    guard !SystemPermissions.accessibility else {
      refreshPermissions()
      return
    }
    if accessibilityRequested {
      openPrivacy("Privacy_Accessibility")
      return
    }
    accessibilityRequested = true
    SystemPermissions.requestAccessibility()
    refreshPermissions()
  }
  func requestInputMonitoring() {
    guard !SystemPermissions.inputMonitoring else {
      refreshPermissions()
      return
    }
    if inputMonitoringRequested {
      openPrivacy("Privacy_ListenEvent")
      return
    }
    inputMonitoringRequested = true
    SystemPermissions.requestInputMonitoring()
    refreshPermissions()
  }
  // Core Audio has no public preflight check for this permission.
  func openSystemAudioPrivacy() {
    openPrivacy("Privacy_ScreenCapture")
  }

  func openPrivacy(_ anchor: String) { SystemPermissions.openPrivacy(anchor) }
  func refreshPermissions(force: Bool = true) {
    let previous = (
      microphoneStatus, accessibilityGranted,
      inputMonitoringGranted, hotkeysReady, secureInputActive, hotkeyStatus
    )
    let now = ProcessInfo.processInfo.systemUptime
    hotkeys.pollSecureInput()
    let secureInput = hotkeys.secureInputStatus.active
    if secureInputActive != secureInput { secureInputActive = secureInput }
    let stable =
      accessibilityGranted && hotkeys.isInstalled(accessibilityGranted: accessibilityGranted)
      && !accessibilityRequested && !inputMonitoringRequested
    if permissionRefreshPolicy.shouldProbe(now: now, force: force, stable: stable) {
      let microphone = SystemPermissions.microphone
      if microphoneStatus != microphone { microphoneStatus = microphone }
      let accessibility = hotkeys.accessibilityGranted()
      if accessibilityGranted != accessibility {
        accessibilityGranted = accessibility
        accessibilityRequested = false
        if !accessibility { hotkeys.shutdown() }
      }
      let inputMonitoring = SystemPermissions.inputMonitoring
      if inputMonitoringGranted != inputMonitoring {
        inputMonitoringGranted = inputMonitoring
        inputMonitoringRequested = false
      }
    }
    var keysReady = hotkeys.isInstalled(accessibilityGranted: accessibilityGranted)
    if accessibilityGranted, !keysReady, now - lastHotkeyInstallAttempt >= 5 {
      lastHotkeyInstallAttempt = now
      keysReady = hotkeys.install(accessibilityGranted: accessibilityGranted)
    }
    if hotkeysReady != keysReady { hotkeysReady = keysReady }
    let status = hotkeys.status(accessibilityGranted: accessibilityGranted)
    if hotkeyStatus != status { hotkeyStatus = status }
    let changed =
      previous.0 != microphoneStatus || previous.1 != accessibilityGranted
      || previous.2 != inputMonitoringGranted || previous.3 != hotkeysReady
      || previous.4 != secureInputActive || previous.5 != hotkeyStatus
    if !didLogInitialPermissions || changed {
      let event = didLogInitialPermissions ? "changed" : "initial"
      didLogInitialPermissions = true
      DiagnosticLog.shared.event(
        "permissions", event,
        "mic=\(microphoneStatus.rawValue) ax=\(accessibilityGranted) system_audio=not_queryable input=\(inputMonitoringGranted) hotkeys=\(hotkeysReady) hotkey_status=\(hotkeyStatus.logValue) secure_input=\(secureInputActive ? "active" : "inactive")"
      )
    }
  }

  func prepareShutdown(savesFiles: Bool = true) {
    modelShutdown = true
    restoreTask?.cancel()
    history.audio.stop()
    meeting.prepareShutdown()
    files.prepareShutdown(saveCurrent: savesFiles)
    dictation.prepareShutdown()
  }

  nonisolated static func finishShutdown(closingAudioAdmission: Bool = false) {
    HistoryAudioFile.finalizeAllBeforeExit(closeAdmission: closingAudioAdmission)
    MeetingJournal.writer.sync {}
  }

  nonisolated static func finishShutdown(
    afterFiles gate: DispatchSemaphore,
    allowance: TimeInterval = FileTranscriptionSession.saveAllowance,
    abandon: @Sendable () -> Void,
    finalize: @Sendable (_ last: Bool) -> Void = {
      AppServices.finishShutdown(closingAudioAdmission: $0)
    }
  ) {
    let deadline = DispatchTime.now() + allowance
    finalize(false)
    if gate.wait(timeout: deadline) == .timedOut { abandon() }
    finalize(true)
  }

  func shutdown() {
    prepareShutdown(savesFiles: false)
    if !QuitCompletionWaiter.waitForCompletion(work: {
      Self.finishShutdown(closingAudioAdmission: true)
    }) {
      DiagnosticLog.shared.event(
        "app", "shutdown_timeout", "ms=\(Int(QuitCompletionWaiter.defaultLimit * 1_000))")
    }
  }
}
