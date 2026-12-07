import AppKit
import Combine
import DictApplication
import DictCore
import Synchronization
import UniformTypeIdentifiers

@MainActor
final class FileTranscriptionSession: ObservableObject {
  @Published private(set) var items: [FileQueueItem] = []
  @Published private(set) var selectedID: UUID?
  @Published private(set) var running = false
  @Published private(set) var message = L10n.text("files.choose-an-audio-recording-up")
  @Published var identifySpeakers = true
  @Published var compareChunks = true
  private var followsQueue = true
  private var dictationRequested = false
  private var dictationStarted = false
  private var dictationHold: Task<Void, Never>?
  private var dictationDeadline: ContinuousClock.Instant?
  private let dictationWait: Duration
  private var stopping = false
  private var shutdownSignaled = false
  nonisolated static let saveAllowance: TimeInterval = 5
  private nonisolated let saveAbandoned = Mutex(false)
  private nonisolated let saveDeadline = Mutex<ContinuousClock.Instant?>(nil)
  nonisolated let shutdownGate = DispatchSemaphore(value: 0)
  private let loadRecord: @Sendable (UUID) throws -> FileTranscript?
  var hooks: HookService?
  private var preparation: Task<Void, Never>?
  private var session: RecognitionSession?
  private let recognizer: any FileRecognizing
  private let inspectDuration: @Sendable (URL) async throws -> Double
  private let workflow: FileTranscriptionWorkflow
  private let historySaved: @MainActor () -> Void
  private let historySaveFailed: @MainActor (Error) -> Void
  private let preferences: Preferences
  private let ready: () -> Bool
  private let speakerModelsReady: () -> Bool
  private let matchSaved: @Sendable (UUID) -> Void

  init(
    recognizer: any FileRecognizing, workflow: FileTranscriptionWorkflow, preferences: Preferences,
    historySaved: @escaping @MainActor () -> Void,
    historySaveFailed: @escaping @MainActor (Error) -> Void,
    inspectDuration: @escaping @Sendable (URL) async throws -> Double,
    ready: @escaping () -> Bool, speakerModelsReady: @escaping () -> Bool,
    matchSaved: @escaping @Sendable (UUID) -> Void = { _ in },
    loadRecord: @escaping @Sendable (UUID) throws -> FileTranscript? = { _ in nil },
    dictationWait: Duration = .seconds(15)
  ) {
    self.loadRecord = loadRecord
    self.dictationWait = dictationWait
    self.matchSaved = matchSaved
    self.recognizer = recognizer
    self.workflow = workflow
    self.inspectDuration = inspectDuration
    self.historySaved = historySaved
    self.historySaveFailed = historySaveFailed
    self.preferences = preferences
    self.ready = ready
    self.speakerModelsReady = speakerModelsReady
  }

  var selected: FileQueueItem? { items.first { $0.id == selectedID } }
  var transcript: FileTranscript? { selected?.transcript }
  var audit: DiarizationAudit? { selected?.audit }
  var reviewCandidates: [DiarizationAudit.PipelineObservation] { selected?.reviewCandidates ?? [] }
  var splitCandidates: [DiarizationSplitReview.Candidate] { selected?.splitCandidates ?? [] }
  var selectedRunning: Bool { selected?.status == .running }
  var selectedBusy: Bool { selected?.isActive == true }
  var canRetry: Bool { selected?.status == .failed }
  var busy: Bool { items.contains { $0.isActive } }
  var unsaved: Bool { items.contains { $0.unsaved } }

  func select(_ id: UUID) {
    guard let target = items.first(where: { $0.id == id }) else { return }
    followsQueue = target.status == .running
    changeSelection(to: id)
  }

  private func changeSelection(to id: UUID) {
    let previous = selectedID
    selectedID = id
    if let previous, previous != id { evict(previous) }
    guard let item = items.first(where: { $0.id == id }), item.transcript == nil,
      let record = item.recordID
    else { return }
    do {
      guard let loaded = try loadRecord(record) else {
        message = L10n.text("history.record-missing")
        return
      }
      update(id) { $0.transcript = loaded }
    } catch {
      message = L10n.error(error)
    }
  }

  private func evictUnselected() {
    for item in items where item.id != selectedID { evict(item.id) }
  }

  private func evict(_ id: UUID) {
    update(id) {
      guard $0.evictable else { return }
      $0.transcript = nil
    }
  }

  func chooseFiles() {
    guard modelBlocker() == nil else { return explainModelBlocker() }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = MediaAudioFile.chooserTypes
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK else { return }
    enqueue(panel.urls)
  }

  func enqueue(_ urls: [URL]) {
    guard !urls.isEmpty, !stopping else { return }
    guard modelBlocker() == nil else { return explainModelBlocker() }
    let added = urls.map {
      FileQueueItem(
        url: $0, identifySpeakers: identifySpeakers,
        compareChunks: identifySpeakers && compareChunks)
    }
    items.append(contentsOf: added)
    if selectedID == nil { selectedID = added[0].id }
    let waiting = items.filter { $0.status == .waiting }.count
    DiagnosticLog.shared.event("file", "queued", "added=\(added.count) waiting=\(waiting)")
    resume()
  }

  func retryFile() {
    guard canRetry, !stopping, let id = selectedID,
      let index = items.firstIndex(where: { $0.id == id })
    else { return }
    guard modelBlocker() == nil else { return explainModelBlocker() }
    var item = items.remove(at: index)
    item.status = .waiting
    item.detail = nil
    item.identifySpeakers = identifySpeakers
    item.compareChunks = identifySpeakers && compareChunks
    items.append(item)
    resume()
  }

  func dictationWanted() {
    guard running, !dictationRequested, items.contains(where: { $0.status == .waiting }) else {
      return
    }
    dictationRequested = true
    DiagnosticLog.shared.event("file", "dictation_requested")
  }

  private func clearDictationHold() {
    dictationHold?.cancel()
    dictationHold = nil
    dictationDeadline = nil
    dictationRequested = false
    dictationStarted = false
  }

  func dictationRecordingStarted() {
    guard dictationRequested else { return }
    dictationHold?.cancel()
    dictationHold = nil
    dictationStarted = true
  }

  private func holdsForDictation(recordingActive: Bool) -> Bool {
    guard dictationRequested else { return false }
    if dictationStarted {
      if !recordingActive { clearDictationHold() }
      return false
    }
    if recordingActive {
      dictationHold?.cancel()
      dictationHold = nil
      return false
    }
    let deadline = dictationDeadline ?? ContinuousClock.now.advanced(by: dictationWait)
    dictationDeadline = deadline
    guard ContinuousClock.now < deadline else {
      clearDictationHold()
      return false
    }
    if dictationHold == nil {
      dictationHold = Task { @MainActor [weak self] in
        try? await Task.sleep(until: deadline, clock: .continuous)
        guard !Task.isCancelled, let self else { return }
        DiagnosticLog.shared.event("file", "dictation_wait_expired")
        self.clearDictationHold()
        self.resume()
      }
      message = L10n.text("files.waiting-for-dictation")
    }
    return true
  }

  func resume() {
    guard !running, !stopping else { return }
    guard let item = items.first(where: { $0.status == .waiting }) else {
      clearDictationHold()
      return
    }
    let recordingActive: Bool
    if case .activeRecording = workflow.blocker(
      ready: { true }, identifySpeakers: false, speakerModelsReady: { true })
    {
      recordingActive = true
    } else {
      recordingActive = false
    }
    if holdsForDictation(recordingActive: recordingActive) { return }
    switch workflow.blocker(
      ready: ready, identifySpeakers: item.identifySpeakers, speakerModelsReady: speakerModelsReady)
    {
    case .activeRecording:
      message = L10n.text("files.waiting-for-the-recording")
    case .speechModel:
      fail(item.id, L10n.text("files.install-parakeet-ultra-in-settings"))
    case .speakerModels:
      fail(item.id, L10n.text("files.set-up-nemotron-3-in"))
    case nil:
      start(item)
    }
  }

  private func modelBlocker() -> FileTranscriptionWorkflow.Blocker? {
    let blocker = workflow.blocker(
      ready: ready, identifySpeakers: identifySpeakers, speakerModelsReady: speakerModelsReady)
    if case .activeRecording = blocker { return nil }
    return blocker
  }

  private func explainModelBlocker() {
    switch modelBlocker() {
    case .speechModel: message = L10n.text("files.install-parakeet-ultra-in-settings")
    case .speakerModels: message = L10n.text("files.set-up-nemotron-3-in")
    default: break
    }
  }

  private func update(_ id: UUID, _ change: (inout FileQueueItem) -> Void) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    change(&items[index])
  }

  private func fail(_ id: UUID, _ detail: String) {
    update(id) {
      $0.status = .failed
      $0.detail = detail
    }
    DiagnosticLog.shared.event("file", "finished", "outcome=failed reason=model_missing")
    evictUnselected()
    resume()
  }

  private func start(_ item: FileQueueItem) {
    running = true
    guard
      workflow.begin(
        ready: ready, identifySpeakers: item.identifySpeakers,
        speakerModelsReady: speakerModelsReady)
    else {
      running = false
      return
    }
    let id = item.id
    let url = item.url
    let identifySpeakers = item.identifySpeakers
    update(id) {
      $0.reset()
      $0.status = .running
      $0.transcript = workflow.makeTranscript(
        source: $0.name, duration: 0, identifySpeakers: identifySpeakers)
    }
    if followsQueue || selectedID == nil { changeSelection(to: id) }
    DiagnosticLog.shared.event(
      "file", "start",
      "type=\(url.pathExtension) asr=parakeet-ultra")
    let current = RecognitionSession()
    session = current
    message = L10n.text("files.reading-the-file")
    let scoped = url.startAccessingSecurityScopedResource()
    preparation = Task { @MainActor in
      do {
        try Task.checkCancellation()
        let duration = try await inspectDuration(url)
        try Task.checkCancellation()
        update(id) {
          $0.transcript = workflow.makeTranscript(
            source: $0.name, duration: duration, identifySpeakers: identifySpeakers)
        }
        let output = try await recognizer.transcribeFile(
          url, session: current,
          identifySpeakers: identifySpeakers,
          compareChunks: item.compareChunks,
          update: {
            [weak self] duration, end, segments in
            guard let self, self.session === current else { return }
            self.update(id) {
              self.workflow.append(
                segments, source: $0.name, duration: duration, until: end,
                identifySpeakers: identifySpeakers, to: &$0.transcript)
              if end > 0 { $0.unsaved = true }
            }
            DiagnosticLog.shared.event("file", "update", "end=\(end) segments=\(segments.count)")
            if !current.cancelled { self.message = L10n.text("files.recognizing-words") }
          },
          stage: { [weak self] stage in
            guard let self, self.session === current, !current.cancelled else { return }
            self.message = stage
          })
        guard self.session === current, !current.cancelled else { throw CancellationError() }
        update(id) {
          workflow.apply(output, duration: duration, to: &$0.transcript)
          $0.transcript?.recognition = RecognitionProvenance.record(
            segments: output.segments, audit: output.audit, preset: "fast128",
            mode: SavedRecognition.fileMode, warnings: output.asrWarnings)
          $0.audit = output.audit
          $0.splitCandidates = output.splitCandidates
          $0.reviewCandidates = output.reviewCandidates
        }
        if scoped { url.stopAccessingSecurityScopedResource() }
        complete(.success(()), id: id, session: current)
      } catch {
        if scoped { url.stopAccessingSecurityScopedResource() }
        complete(
          .failure(current.cancelled ? CancellationError() : error), id: id, session: current)
      }
    }
  }

  private func complete(
    _ result: Result<Void, Error>, id: UUID, session current: RecognitionSession
  ) {
    guard session === current, let item = items.first(where: { $0.id == id }) else { return }
    var transcript = item.transcript
    let completion = workflow.finish(
      result, transcript: &transcript, identifySpeakers: item.identifySpeakers)
    update(id) {
      $0.transcript = transcript
      switch completion {
      case .success, .warnings, .speechOnly: $0.status = .done
      case .cancelled: $0.status = .cancelled
      case .failed(let error), .diarizationFailed(let error):
        $0.status = .failed
        $0.detail = L10n.error(error)
      }
    }
    running = false
    session = nil
    preparation = nil
    DiagnosticLog.shared.event(
      "file", "finished",
      "outcome=\(completion.diagnosticOutcome) segments=\(transcript?.segments.count ?? 0) processed=\(transcript?.processedUntil ?? 0) duration=\(transcript?.duration ?? 0)"
    )
    if completion.sendsFileHook, let transcript, !transcript.segments.isEmpty {
      hooks?.fileTranscribed(transcript)
    }
    switch completion {
    case .success:
      message = L10n.text("files.done-review-the-speakers-and")
    case .warnings:
      message = L10n.text("files.done-with-recognition-warnings-check")
    case .speechOnly:
      message = L10n.text("files.done-recognized-text-without-speaker")
    case .cancelled:
      message = L10n.text("files.canceled-you-can-save-the")
    case .failed(let error):
      message = L10n.text("files.error-you-can-save-the", L10n.error(error))
    case .diarizationFailed(let error):
      message = L10n.text("files.could-not-identify-speakers-you", L10n.error(error))
    }
    var wasCancelled = false
    if case .cancelled = completion { wasCancelled = true }
    let recordID = UUID()
    let mayStore = mayStoreResult
    do {
      if mayStore,
        try workflow.saveIfEligible(
          transcript, enabled: preferences.saveHistory, id: recordID)
      {
        update(id) {
          $0.recordID = recordID
          $0.unsaved = false
          $0.diverged = false
        }
        if selectedID != id { evict(id) }
        if preferences.keepsAudio, transcript?.segments.isEmpty == false,
          mayStoreResult
        {
          let url = item.url
          let workflow = workflow
          let matchSaved = matchSaved
          _ = HistoryAudioFile.copy(
            from: url, enabled: preferences.keepsAudio,
            limitSeconds: wasCancelled ? transcript?.processedUntil : nil,
            onStored: { name in
              try workflow.linkAudio(name, to: recordID)
              matchSaved(recordID)
            },
            onOpened: { name in try workflow.markAudioInProgress(name, for: recordID) })
        }
        historySaved()
      }
    } catch {
      historySaveFailed(error)
    }
    resume()
    signalShutdownIfIdle()
  }

  func renameSpeaker(_ id: String, name: String) {
    guard !selectedBusy, let item = selectedID, var document = transcript,
      FileSpeakerEdits.rename(id, name: name, in: &document)
    else { return }
    update(item) {
      $0.transcript = document
      $0.unsaved = true
      $0.diverged = true
    }
  }

  func assignSpeaker(_ index: Int, _ newSpeaker: String?) {
    guard !selectedBusy, let item = selectedID, var document = transcript else { return }
    let previous =
      document.segments.indices.contains(index) ? document.segments[index].speakerID : nil
    guard FileSpeakerEdits.assign(newSpeaker, at: index, in: &document) else { return }
    update(item) {
      $0.transcript = document
      $0.unsaved = true
      $0.diverged = true
    }
    DiagnosticLog.shared.event(
      "diarization", "manual_speaker_override",
      "segment=\(index) from=\(previous ?? "unknown") to=\(newSpeaker ?? "unknown")")
  }

  func addSpeaker(_ index: Int) {
    guard let transcript else { return }
    assignSpeaker(index, FileSpeakerEdits.nextID(in: transcript))
  }

  func confirmSameSpeaker(_ candidateIndex: Int) {
    guard !selectedBusy, let item = selectedID,
      splitCandidates.indices.contains(candidateIndex), let transcript
    else { return }
    let candidate = splitCandidates[candidateIndex]
    let edited = SpeakerReviewEdits.mergeEpisode(transcript.segments, candidate: candidate)
    guard edited.changed > 0 else {
      message =
        L10n.text("files.there-are-no-complete-segments")
      return
    }
    update(item) {
      $0.transcript?.segments = edited.segments
      $0.unsaved = true
      $0.diverged = true
      $0.splitCandidates.remove(at: candidateIndex)
    }
    message = L10n.text("files.updated-segments-in-this-episode", Int64(edited.changed))
    DiagnosticLog.shared.event(
      "diarization", "human_confirmed_local_merge",
      "at=\(candidate.transition) from=\(candidate.afterSpeaker) to=\(candidate.beforeSpeaker) segments=\(edited.changed)"
    )
  }

  func cancel(_ id: UUID) {
    guard let item = items.first(where: { $0.id == id }) else { return }
    switch item.status {
    case .waiting:
      update(id) { $0.status = .cancelled }
      DiagnosticLog.shared.event("file", "cancel_waiting")
      if !items.contains(where: { $0.status == .waiting }) { clearDictationHold() }
      evictUnselected()
    case .running: cancelCurrent()
    case .done, .failed, .cancelled: break
    }
  }

  func cancelAll() {
    let waiting = items.indices.filter { items[$0].status == .waiting }
    for index in waiting { items[index].status = .cancelled }
    DiagnosticLog.shared.event("file", "cancel_all", "waiting=\(waiting.count) running=\(running)")
    clearDictationHold()
    evictUnselected()
    cancelCurrent()
  }

  private func cancelCurrent() {
    guard running else { return }
    session?.cancel()
    preparation?.cancel()
    message = L10n.text("files.canceling")
  }

  func prepareShutdown(
    saveCurrent: Bool = true, allowance: TimeInterval = FileTranscriptionSession.saveAllowance
  ) {
    if saveCurrent {
      let deadline = ContinuousClock.now.advanced(by: .seconds(allowance))
      saveDeadline.withLock { $0 = deadline }
    } else {
      abandonSave()
    }
    stopping = true
    cancelAll()
    signalShutdownIfIdle()
  }

  private nonisolated var mayStoreResult: Bool {
    if saveAbandoned.withLock({ $0 }) { return false }
    guard let deadline = saveDeadline.withLock({ $0 }) else { return true }
    return ContinuousClock.now < deadline
  }

  nonisolated func abandonSave() {
    saveAbandoned.withLock { $0 = true }
  }

  func didExportSelected() {
    if let item = selectedID { update(item) { $0.unsaved = false } }
  }

  private func signalShutdownIfIdle() {
    guard stopping, !running, !shutdownSignaled else { return }
    shutdownSignaled = true
    shutdownGate.signal()
  }
  func saveAudit() {
    guard !selectedBusy, let audit else { return }
    let panel = NSSavePanel()
    let name = URL(fileURLWithPath: audit.source).deletingPathExtension().lastPathComponent
    panel.nameFieldStringValue = name + "-diarization-audit.json"
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try audit.json().write(to: url, options: .atomic)
      DiagnosticLog.shared.event("file", "audit_export_success")
      message = L10n.text("files.diagnostics-saved", "\(url.lastPathComponent)")
    } catch {
      DiagnosticLog.shared.event("file", "audit_export_failed", "error_type=\(type(of: error))")
      message = L10n.text("files.could-not-save-diagnostics", L10n.error(error))
    }
  }

  func save(_ format: String) {
    guard let transcript, !selectedBusy, transcript.processedUntil > 0 else { return }
    let base = URL(fileURLWithPath: transcript.source).deletingPathExtension().lastPathComponent
    do {
      if let url = try TranscriptExporter.save(transcript, format: format, basename: base) {
        DiagnosticLog.shared.event("file", "export_success", "format=\(format)")
        didExportSelected()
        message = L10n.text("dictation.saved", "\(url.lastPathComponent)")
      }
    } catch {
      DiagnosticLog.shared.event(
        "file", "export_failed", "format=\(format) error_type=\(type(of: error))")
      message = L10n.text("files.could-not-save", L10n.error(error))
    }
  }
}
