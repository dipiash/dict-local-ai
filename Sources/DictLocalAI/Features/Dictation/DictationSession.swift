import AppKit
import Combine
import DictApplication
import DictCore

@MainActor
final class DictationSession: ObservableObject {
  let preferences: Preferences
  private let workflow: DictationWorkflow
  private let historySaved: @MainActor () -> Void
  private let historySaveFailed: @MainActor (Error) -> Void
  private let matchSaved: @Sendable (UUID) -> Void
  let hotkeys: Hotkeys
  private let services: any DictationRecognizing
  private var lease: ModeCoordinator.Lease?
  var ready: () -> Bool = { false }
  @Published private(set) var transcript: FileTranscript?
  private var pipeline: (any DictationRecognizingPipeline)?
  private var preparation: Task<Void, Never>?
  private var awaitingInitialPipeline = false
  private var pendingFinish = false
  private var preparingMicrophone = false
  private var audioRequestID = UUID()
  @Published private(set) var phase = DictationPhase.idle {
    didSet { hotkeys.updateShortcutAvailability() }
  }
  @Published private(set) var message = ""
  @Published private(set) var text = ""
  @Published private(set) var preview = ""
  private var previewState = LivePreviewState()
  private var windowsDelivered = 0
  @Published var scratchpad = ""
  var internalEditorFocused = false
  private var internalEditorWasTarget = false
  @Published private(set) var elapsed = 0
  @Published private(set) var level: Float = 0
  @Published private(set) var handsFree = false
  @Published private(set) var noticeIsSuccess = false
  @Published private(set) var busyNotice: String?
  private var dismissBlockMessageTask: Task<Void, Never>?
  var insertText: (String, InsertionTarget?, Bool) -> TextInsertionOutcome = {
    TextInsertion.insert($0, target: $1, restoreClipboard: $2)
  }
  var copyText: (String) -> Bool = { TextInsertion.copy($0) }
  var onShowPanel: () -> Void = {}
  var onHidePanel: () -> Void = {}
  var onBlockedByFile: () -> Void = {}
  var onRecordingStarted: () -> Void = {}
  var microphoneAuthorized: () -> Bool = { SystemPermissions.microphone == .authorized }
  var accessibilityGranted: () -> Bool = { SystemPermissions.accessibility }
  var onShowActionResult: () -> Void = {}
  var onHideActionResult: () -> Void = {}
  var onOpenSettings: () -> Void = {}
  var canShowLastResult: Bool { phase == .result && !text.isEmpty }
  var canExportTXT: Bool { !scratchpad.isEmpty || canShowLastResult }
  var canExportJSON: Bool { phase == .result && transcript?.segments.isEmpty == false }
  private var noticeDismissTask: Task<Void, Never>?
  private let makeAudio: (@escaping @MainActor @Sendable () -> Void) -> any DictationCapturing
  private lazy var audio: any DictationCapturing = makeAudio { [weak self] in
    guard let self else { return }
    if self.audio.stalled {
      self.interrupt(reason: L10n.text("dictation.audio-backlog"), cause: "audio_backlog")
    } else {
      self.interrupt(
        reason: L10n.text("dictation.the-microphone-changed-or-disconnected"),
        cause: "microphone_changed")
    }
  }
  private var session: RecognitionSession?
  private var sentSamples = 0
  private var recording: DictationRecording?
  var hooks: HookService?
  private var hookTask: Task<Void, Never>?
  @Published private(set) var recordID: UUID?
  private let captureStop = DictationCaptureStop()
  private let cleanup: DictationRecordCleanup
  private var startedAt: TimeInterval = 0
  private var timer: Timer?
  private var subscriptions = Set<AnyCancellable>()
  private var observers: [NSObjectProtocol] = []
  private var completionTarget: InsertionTarget?
  private var allowInsertion = true
  private var pasteSuppressed = false
  private var holdMode = HoldRecordingMode()
  private var lastWindowUpdate = 0.0

  init(
    preferences: Preferences, hotkeys: Hotkeys, recognizer: any DictationRecognizing,
    makeAudio: @escaping (@escaping @MainActor @Sendable () -> Void) -> any DictationCapturing,
    workflow: DictationWorkflow, historySaved: @escaping @MainActor () -> Void,
    historySaveFailed: @escaping @MainActor (Error) -> Void,
    matchSaved: @escaping @Sendable (UUID) -> Void = { _ in }
  ) {
    self.matchSaved = matchSaved
    self.preferences = preferences
    self.workflow = workflow
    self.makeAudio = makeAudio
    self.historySaved = historySaved
    self.historySaveFailed = historySaveFailed
    self.hotkeys = hotkeys
    self.services = recognizer
    cleanup = DictationRecordCleanup(workflow: workflow, deleted: historySaved)
    hotkeys.onStart = { [weak self] in self?.start(handsFree: false) }
    hotkeys.onFinish = { [weak self] in self?.finish() }
    hotkeys.onFinishWithoutPaste = { [weak self] in self?.finishWithoutPaste() }
    hotkeys.onToggle = { [weak self] in self?.toggle() }
    hotkeys.onCancel = { [weak self] in self?.cancel() }
    hotkeys.isBusy = { [weak self] in self?.phase == .recording || self?.phase == .processing }
    hotkeys.onUnavailable = { [weak self] in
      self?.interrupt(
        reason: L10n.text("dictation.keyboard-input-was-interrupted-recording"),
        cause: "keyboard_unavailable")
    }
    preferences.$hold.sink { [weak self] in self?.hotkeys.hold = $0 }.store(in: &subscriptions)
    preferences.$toggle.sink { [weak self] in self?.hotkeys.toggle = $0 }.store(in: &subscriptions)
    preferences.$showLivePreview.dropFirst().sink { [weak self] shown in
      if !shown { self?.clearPreview() }
    }.store(in: &subscriptions)
    preferences.$enabled.sink { [weak self] enabled in
      self?.hotkeys.enabled = enabled
      if !enabled { self?.cancel() }
    }.store(in: &subscriptions)
    observers.append(
      NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.willSleepNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.interrupt(reason: L10n.text("dictation.the-mac-went-to-sleep"), cause: "sleep")
        }
      })
    observers.append(
      DistributedNotificationCenter.default().addObserver(
        forName: NSNotification.Name("com.apple.screenIsLocked"),
        object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.interrupt(
            reason: L10n.text("dictation.the-screen-locked-you-can"), cause: "screen_locked")
        }
      })
    timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    _ = hotkeys.install()
  }
  func start(handsFree: Bool) {
    guard let acquired = workflow.start(enabled: preferences.enabled, phase: phase) else {
      let busy = workflow.busy
      DiagnosticLog.shared.event(
        "dictation", "start_rejected", "phase=\(phase) busy=\(busy.rawValue)")
      if preferences.enabled, phase.canStart, let key = Self.blockedDictationMessageKey(busy) {
        explainDictationBlock(L10n.text(key))
        if busy == .file { onBlockedByFile() }
      }
      return
    }
    dismissDictationBlock()
    noticeDismissTask?.cancel()
    onHideActionResult()
    onHidePanel()
    completionTarget = nil
    internalEditorWasTarget = false
    DiagnosticLog.shared.event("dictation", "start", "target=deferred_until_finish")
    lease = acquired
    guard ready() else {
      workflow.release(lease)
      showActionMessage(L10n.text("dictation.download-a-model-in-settings"))
      return
    }
    guard microphoneAuthorized() else {
      workflow.release(lease)
      showActionMessage(L10n.text("dictation.allow-microphone-access-in-the"))
      return
    }
    guard accessibilityGranted() else {
      workflow.release(lease)
      showActionMessage(L10n.text("dictation.allow-accessibility-access-in-the"))
      return
    }
    let current = RecognitionSession()
    audioRequestID = UUID()
    let requestID = audioRequestID
    session = current
    phase = .processing
    pendingFinish = false
    pasteSuppressed = false
    holdMode.started(handsFree: handsFree)
    preparingMicrophone = false
    message = L10n.text("dictation.preparing-to-record")
    lastWindowUpdate = ProcessInfo.processInfo.systemUptime
    onShowPanel()
    awaitingInitialPipeline = true
    preparation = Task {
      do {
        let engine = try await services.makeDictationPipeline(
          onUpdate: { [weak self] segments, end in
            guard let self, self.session === current, !current.cancelled else { return }
            self.transcript?.segments.append(contentsOf: segments)
            self.transcript?.processedUntil = end
            self.windowsDelivered += 1
            self.previewState.windowDelivered(count: self.windowsDelivered)
            self.preview = self.previewState.text
            self.workflow.appendToRecord(segments, until: end)
            self.lastWindowUpdate = ProcessInfo.processInfo.systemUptime
            DiagnosticLog.shared.event(
              "dictation", "decoded", "segments=\(segments.count) until=\(end)")
          },
          onFailure: { [weak self] error in
            guard let self, self.session === current, !current.cancelled else { return }
            self.interrupt(reason: L10n.error(error), cause: "recognition_failed")
          })
        guard self.session === current, !current.cancelled else {
          engine.cancel()
          return
        }
        awaitingInitialPipeline = false
        pipeline = engine
        DiagnosticLog.shared.event("dictation", "models_ready")
        preparingMicrophone = true
        DiagnosticLog.shared.event("dictation", "microphone_start_requested")
        let selectedDevice = preferences.microphone
        // Core Audio can block while opening the input node.
        Task { [weak self] in
          try? await Task.sleep(for: .seconds(10))
          guard let self, self.session === current, self.preparingMicrophone else { return }
          DiagnosticLog.shared.event("audio", "engine_start_timeout", "after=10s")
          self.interrupt(
            reason:
              L10n.text("dictation.the-microphone-did-not-start"),
            cause: "microphone_start_timeout")
        }
        try await audio.start(deviceID: selectedDevice, requestID: requestID)
        guard self.session === current, !current.cancelled, !Task.isCancelled else {
          await audio.stop(requestID: requestID, discard: false)
          return
        }
        preparingMicrophone = false
        DiagnosticLog.shared.event("dictation", "microphone_started")
        self.handsFree = handsFree
        startedAt = ProcessInfo.processInfo.systemUptime
        elapsed = 0
        level = 0
        text = ""
        transcript = FileTranscript(source: L10n.text("menu.dictation-label"), duration: 0)
        transcript?.startedAt = Date()
        message = L10n.text("dictation.listening")
        sentSamples = 0
        windowsDelivered = 0
        previewState = LivePreviewState()
        openRecording()
        allowInsertion = !pasteSuppressed
        phase = .recording
        onRecordingStarted()
        onShowPanel()
        if pendingFinish { finish() }
      } catch {
        guard self.session === current else { return }
        awaitingInitialPipeline = false
        preparingMicrophone = false
        DiagnosticLog.shared.event("dictation", "start_failed", "error=\(type(of: error))")
        self.pipeline?.cancel()
        self.pipeline = nil
        self.session = nil
        await self.audio.stop(requestID: requestID, discard: false)
        self.workflow.release(lease)
        self.lease = nil
        showActionMessage(L10n.error(error))
      }
    }
  }
  private func openRecording() {
    let workflow = workflow
    let keeps = preferences.keepsAudio && preferences.saveHistory
    let opened = DictationRecording(
      keepsAudio: keeps, link: { name, id in try workflow.linkAudio(name, to: id) },
      unlink: { id in try workflow.unlinkAudio(of: id) })
    recording = opened
    if let opened { audio.attach { opened.write($0) } }
    transcript?.audioFileInProgress = opened?.pendingName
    if let transcript {
      recordID = workflow.beginRecord(transcript, saveHistory: preferences.saveHistory)
    }
    opened?.bind(record: recordID)
  }
  static func blockedDictationMessageKey(_ busy: DictationWorkflow.Busy) -> String? {
    switch busy {
    case .meeting: "dictation.busy-meeting"
    case .file: "dictation.busy-file"
    case .none: nil
    }
  }
  private func explainDictationBlock(_ value: String) {
    dismissBlockMessageTask?.cancel()
    busyNotice = value
    onShowPanel()
    dismissBlockMessageTask = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(3000)) } catch { return }
      self?.dismissDictationBlock()
    }
  }
  private func dismissDictationBlock() {
    dismissBlockMessageTask?.cancel()
    guard busyNotice != nil else { return }
    busyNotice = nil
    if phase == .idle { onHidePanel() }
  }
  func toggle() {
    DiagnosticLog.shared.event(
      "dictation", "hotkey_toggle", "phase=\(phase) handsFree=\(handsFree)")
    if phase == .recording {
      if handsFree {
        finish()
      } else {
        handsFree = true
        holdMode.switchedToHandsFree()
      }
    } else if phase == .processing, pipeline == nil || preparingMicrophone {
      DiagnosticLog.shared.event("dictation", "cancel_preparation_by_toggle")
      cancel()
    } else if phase.canStart {
      start(handsFree: true)
    }
  }
  private var ticks = 0
  private func tick() {
    ticks += 1
    hotkeys.pollSecureInput()
    guard phase == .recording, session != nil else { return }
    elapsed = min(
      DictationWorkflow.maximumSeconds, Int(ProcessInfo.processInfo.systemUptime - startedAt))
    level = audio.level
    let delta = audio.drain()
    sentSamples += delta.count
    if recording?.backlogged == true {
      interrupt(reason: L10n.text("dictation.audio-backlog"), cause: "audio_backlog")
      return
    }
    if !delta.isEmpty {
      let accepted = pipeline?.append(
        samples: delta, at: Double(sentSamples - delta.count) / 16_000)
      if accepted == false { DiagnosticLog.shared.event("dictation", "audio_backpressure") }
    }
    requestPreview()
    if elapsed > 15, ticks % 25 == 0,
      ProcessInfo.processInfo.systemUptime - lastWindowUpdate > 25
    {
      DiagnosticLog.shared.event("dictation", "asr_no_updates", "elapsed=\(elapsed)")
    }
    if workflow.shouldFinish(elapsed: elapsed, sampleCount: audio.count) { finish() }
  }
  private func requestPreview() {
    guard preferences.showLivePreview else {
      if !preview.isEmpty { clearPreview() }
      return
    }
    guard let current = session,
      let token = previewState.request(at: ProcessInfo.processInfo.systemUptime)
    else { return }
    pipeline?.requestPreview { [weak self] text, generation in
      guard let self, self.session === current, self.phase == .recording,
        self.preferences.showLivePreview,
        self.previewState.deliver(text, token: token, generation: generation)
      else { return }
      self.preview = text
      DiagnosticLog.shared.event("dictation", "preview", "chars=\(text.count)")
    }
  }
  private func clearPreview() {
    previewState.clear()
    preview = ""
    pipeline?.cancelPreview()
  }
  func finishWithoutPaste() {
    guard holdMode.endsOnRelease else { return }
    pasteSuppressed = true
    allowInsertion = false
    finish()
  }
  func finish() {
    if phase == .processing, awaitingInitialPipeline || preparingMicrophone,
      holdMode.endsOnRelease
    {
      cancel()
      return
    }
    if phase == .processing, pipeline == nil || preparingMicrophone {
      pendingFinish = true
      return
    }
    guard phase == .recording, let session else { return }
    completionTarget = TextInsertion.target()
    internalEditorWasTarget = internalEditorFocused && NSApp.isActive
    DiagnosticLog.shared.event(
      "dictation", "finish",
      "samples=\(audio.count) target=\(completionTarget == nil ? "none" : "present")")
    phase = .processing
    message = L10n.text("dictation.recognizing")
    level = 0
    clearPreview()
    let requestID = audioRequestID
    Task { [weak self] in
      guard let self else { return }
      let tail = await self.audio.stopAndDrain(requestID: requestID)
      guard self.session === session, !session.cancelled else { return }
      self.sentSamples += tail.count
      if self.sentSamples == 0 {
        DiagnosticLog.shared.event("dictation", "empty_capture")
        self.cancel()
        self.showTransientNotice(
          L10n.text("dictation.no-speech-detected"), duration: .milliseconds(2600))
        return
      }
      self.recording?.close()
      if !tail.isEmpty {
        _ = self.pipeline?.append(
          samples: tail,
          at: Double(self.sentSamples - tail.count) / 16_000)
      }
      self.complete(session)
    }
  }
  private func complete(_ current: RecognitionSession) {
    DiagnosticLog.shared.event("dictation", "recognition_finishing", "samples=\(sentSamples)")
    pipeline?.finish { [weak self] result in
      guard let self, self.session === current else { return }
      switch result {
      case .success:
        let duration = Double(self.sentSamples) / 16_000
        guard self.hooks?.isOn == true,
          let preview = DictationCompletion(transcript: self.transcript, duration: duration)
        else {
          self.deliver(insertText: nil)
          return
        }
        self.hookTask = Task { @MainActor [weak self] in
          let replacement = await self?.hooks?.beforeInsert(
            preview.text, transcript: preview.transcript)
          guard let self, !Task.isCancelled, self.session === current, !current.cancelled else {
            return
          }
          self.hookTask = nil
          self.deliver(insertText: replacement)
        }
      case .failure(let error):
        DiagnosticLog.shared.event("dictation", "recognition_failed", "error=\(type(of: error))")
        self.interruptRecord()
        self.workflow.release(self.lease)
        self.pipeline?.cancel()
        self.pipeline = nil
        self.phase = .failed
        self.message = L10n.text("dictation.recognition-failed", L10n.error(error))
        self.onHidePanel()
        self.onShowActionResult()
      }
    }
  }
  private func deliver(insertText: String?) {
    let duration = Double(self.sentSamples) / 16_000
    self.transcript?.audioTruncated = self.recording?.truncated == true ? true : nil
    let completion = DictationCompletion(transcript: self.transcript, duration: duration)
    let recordID = self.recordID ?? UUID()
    let recordExists = self.recordID != nil
    let recording = self.recording
    self.recording = nil
    self.recordID = nil
    self.workflow.release(self.lease)
    self.pipeline = nil
    self.audio.erase()
    self.session = nil
    self.text = completion?.text ?? ""
    guard let completion else {
      self.transcript?.duration = duration
      self.transcript?.complete = true
      self.cleanup.delete(recordExists ? recordID : nil)
      recording?.discard()
      self.showTransientNotice(
        L10n.text("dictation.no-speech-detected"), duration: .milliseconds(2600))
      return
    }
    self.transcript = completion.transcript
    let saveHistory = self.preferences.saveHistory
    let keepsAudio = self.preferences.keepsAudio
    if !saveHistory { self.cleanup.delete(recordExists ? recordID : nil) }
    let (outcome, history) = self.workflow.finish(
      completion, saveHistory: saveHistory, id: recordID, insertText: insertText,
      recordExists: recordExists,
      insert: { text in
        PasteGate.allows(
          insertionAllowed: self.allowInsertion,
          secureInputActive: self.hotkeys.secureInputIsOnNow())
          ? self.insertText(
            text, self.completionTarget, self.preferences.restoreClipboard) : .unavailable
      },
      insertInEditor: { text in
        self.allowInsertion && self.internalEditorWasTarget && self.internalEditorFocused
          && TextInsertion.insertInFocusedLocalEditor(text)
      },
      copy: { text in
        let copied = self.copyText(text)
        DiagnosticLog.shared.event(
          "insertion", "fallback_clipboard", "success=\(copied) chars=\(text.count)")
        return copied
      })
    switch history {
    case .success: self.historySaved()
    case .failure(let error): self.historySaveFailed(error)
    case nil: break
    }
    recording?.succeeded(saveHistory: saveHistory, keepsAudio: keepsAudio)
    if case .success = history, saveHistory, keepsAudio, let recording {
      let matchSaved = matchSaved
      Task.detached(priority: .utility) {
        if await recording.close().value { matchSaved(recordID) }
      }
    }
    if outcome == .inserted || outcome == .pasteRequested {
      hooks?.notify(
        .dictationInserted, transcript: completion.transcript,
        text: insertText ?? completion.text)
    }
    DiagnosticLog.shared.event(
      "dictation", "completed",
      "chars=\(completion.text.count) insertion=\(outcome) completion_target=\(self.completionTarget == nil ? "none" : "present") audio=\(self.preferences.keepsAudio ? "saved" : "off")"
    )
    switch outcome {
    case .inserted:
      self.showTransientNotice(
        L10n.text("dictation.text-inserted-a-copy-is"), duration: .milliseconds(1800),
        success: true, preserveResult: true)
    case .pasteRequested:
      self.showTransientNotice(
        L10n.text("dictation.paste-requested-check-the-target"),
        duration: .milliseconds(3000), preserveResult: true)
    case .copied:
      self.showTransientNotice(
        L10n.text("dictation.could-not-confirm-the-target"),
        duration: .seconds(6), preserveResult: true)
    case .retained:
      self.phase = .result
      self.message = L10n.text("dictation.could-not-paste-or-update")
      self.onHidePanel()
      self.onShowActionResult()
    }
  }
  func retry() {
    guard workflow.canRetry(phase: phase) else { return }
    guard recording != nil else {
      cancel()
      showTransientNotice(
        L10n.text("dictation.the-recording-has-no-audio"), duration: .milliseconds(2600))
      return
    }
    guard let acquired = workflow.retry() else { return }
    lease = acquired
    let previous = (phase: phase, message: message)
    session?.cancel()
    let current = RecognitionSession()
    session = current
    noticeDismissTask?.cancel()
    onHideActionResult()
    allowInsertion = false
    completionTarget = nil
    phase = .processing
    message = L10n.text("dictation.recognizing-again")
    onShowPanel()
    preparation = Task {
      await captureStop.finished()
      guard self.session === current, !current.cancelled, let recording else { return }
      guard await recording.close().value, recording.sampleCount > 0 else {
        cancel()
        showTransientNotice(
          L10n.text("dictation.the-recording-has-no-audio"), duration: .milliseconds(2600))
        return
      }
      guard !recording.truncated else {
        DiagnosticLog.shared.event("dictation", "retry_refused", "reason=truncated_audio")
        workflow.release(lease)
        session = nil
        phase = previous.phase
        message = L10n.text("dictation.audio-incomplete-retry")
        onHidePanel()
        onShowActionResult()
        return
      }
      var retried = FileTranscript(
        source: L10n.text("menu.dictation-label"),
        duration: Double(recording.sampleCount) / 16_000)
      retried.startedAt = transcript?.startedAt
      retried.audioFileInProgress = recording.pendingName
      transcript = retried
      workflow.beginRetry(recordID, with: retried)
      do {
        let engine = try await services.makeDictationPipeline(
          onUpdate: { [weak self] segments, end in
            guard let self, self.session === current, !current.cancelled else { return }
            self.transcript?.segments.append(contentsOf: segments)
            self.transcript?.processedUntil = end
            self.workflow.appendToRecord(segments, until: end)
            self.lastWindowUpdate = ProcessInfo.processInfo.systemUptime
            DiagnosticLog.shared.event(
              "dictation", "decoded", "segments=\(segments.count) until=\(end)")
          },
          onFailure: { [weak self] error in
            guard let self, self.session === current, !current.cancelled else { return }
            self.interrupt(reason: L10n.error(error), cause: "recognition_failed")
          })
        guard self.session === current, !current.cancelled else {
          engine.cancel()
          return
        }
        pipeline = engine
        sentSamples = 0
        _ = try await recording.replay(session: current) { samples, start in
          _ = engine.append(samples: samples, at: Double(start) / 16_000)
          self.sentSamples = start + samples.count
          await engine.waitForDrain()
        }
        guard !current.cancelled else { return }
        complete(current)
      } catch {
        guard self.session === current else { return }
        workflow.release(lease)
        phase = .failed
        message = L10n.error(error)
        onHidePanel()
        onShowActionResult()
      }
    }
  }
  /// `cause` is a stable code for the log; `reason` is the text shown to the user.
  func interrupt(reason: String, cause: String) {
    guard phase == .recording || phase == .processing else { return }
    DiagnosticLog.shared.event("dictation", "interrupted", "phase=\(phase) reason=\(cause)")
    awaitingInitialPipeline = false
    preparingMicrophone = false
    pendingFinish = false
    let requestID = audioRequestID
    let recording = recording
    captureStop.begin(capture: audio, requestID: requestID, recording: recording)
    interruptRecord()
    hookTask?.cancel()
    hookTask = nil
    session?.cancel()
    pipeline?.cancel()
    pipeline = nil
    preparation?.cancel()
    hotkeys.reset()
    allowInsertion = false
    completionTarget = nil
    workflow.release(lease)
    phase = .interrupted
    message = reason
    level = 0
    clearPreview()
    onHidePanel()
    onShowActionResult()
  }
  func cancel() {
    noticeDismissTask?.cancel()
    dismissDictationBlock()
    DiagnosticLog.shared.event("dictation", "cancel", "phase=\(phase)")
    awaitingInitialPipeline = false
    preparingMicrophone = false
    pendingFinish = false
    hookTask?.cancel()
    hookTask = nil
    session?.cancel()
    session = nil
    workflow.release(lease)
    transcript = nil
    let requestID = audioRequestID
    Task { await audio.stop(requestID: requestID, discard: true) }
    cleanup.delete(recordID)
    recording?.discard()
    recording = nil
    recordID = nil
    pipeline?.cancel()
    pipeline = nil
    preparation?.cancel()
    phase = .idle
    text = ""
    clearPreview()
    message = ""
    level = 0
    completionTarget = nil
    hotkeys.reset()
    onHidePanel()
    onHideActionResult()
  }
  private func interruptRecord() {
    recordID = cleanup.interrupted(
      id: recordID, recording: recording, saveHistory: preferences.saveHistory,
      duration: Double(sentSamples) / 16_000)
  }

  func retryPendingCleanup() { cleanup.retryPending() }

  func save(_ format: String) {
    do {
      let destination: URL?
      switch format {
      case "txt":
        guard canExportTXT else { return }
        let visibleText = scratchpad.isEmpty ? text : scratchpad
        destination = try TranscriptExporter.savePlainText(visibleText, basename: "dictation")
      case "json":
        guard canExportJSON, let transcript else { return }
        destination = try TranscriptExporter.save(transcript, format: "json", basename: "dictation")
      default:
        return
      }
      if let destination {
        message = L10n.text("dictation.saved", "\(destination.lastPathComponent)")
      }
    } catch { message = L10n.error(error) }
  }
  func reopenLatestResult() {
    guard canShowLastResult else { return }
    noticeDismissTask?.cancel()
    onHidePanel()
    onShowActionResult()
  }

  func copyResult() {
    guard !text.isEmpty else { return }
    if TextInsertion.copy(text) {
      message = L10n.text("dictation.text-copied-select-the-target")
    } else {
      message = L10n.text("dictation.could-not-update-the-clipboard")
      DiagnosticLog.shared.event("insertion", "manual_copy_failed")
    }
  }

  func dismissResult() {
    guard phase == .result || phase == .failed || phase == .interrupted else { return }
    if phase == .failed || phase == .interrupted {
      cancel()
      return
    }
    noticeDismissTask?.cancel()
    phase = .idle
    text = ""
    transcript = nil
    message = ""
    onHidePanel()
    onHideActionResult()
  }

  private func showActionMessage(_ value: String) {
    noticeDismissTask?.cancel()
    DiagnosticLog.shared.event("dictation", "action_message", "chars=\(value.count)")
    phase = .result
    text = ""
    noticeIsSuccess = false
    message = value
    onHidePanel()
    onShowActionResult()
  }

  private func showTransientNotice(
    _ value: String, duration: Duration, success: Bool = false,
    preserveResult: Bool = false
  ) {
    noticeDismissTask?.cancel()
    DiagnosticLog.shared.event("dictation", "notice", "chars=\(value.count)")
    noticeIsSuccess = success
    phase = .result
    message = value
    onHideActionResult()
    onShowPanel()
    noticeDismissTask = Task { [weak self] in
      do {
        try await Task.sleep(for: duration)
      } catch { return }
      guard let self, self.phase == .result else { return }
      if preserveResult {
        self.onHidePanel()
      } else {
        self.dismissResult()
      }
    }
  }
  func prepareShutdown() {
    if phase == .interrupted {
      recordID = nil
      recording = nil
    }
    cancel()
    timer?.invalidate()
    hotkeys.shutdown()
  }
}
