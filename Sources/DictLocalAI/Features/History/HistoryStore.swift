import Combine
import DictApplication
import DictCore
import Foundation

@MainActor
final class HistoryStore: ObservableObject {
  @Published private(set) var entries: [RecordingSummary] = []
  @Published private(set) var error: String?
  @Published private var draft = HistoryDraft()
  var draftID: UUID? { draft.id }
  var draftDocument: FileTranscript? { draft.document }
  var draftDirty: Bool { draft.isDirty }
  private var draftLayoutHash: String?
  @Published private var draftOutdated = false
  var linkContext: SpeakerLinkContext? {
    guard let id = draft.id, let layout = draftLayoutHash, !draftOutdated else { return nil }
    return SpeakerLinkContext(recording: id, layoutHash: layout)
  }
  var activeDictationID: () -> UUID? = { nil }
  let audio: HistoryPlaybackController
  private var playbackStateSubscription: AnyCancellable?

  // Keep the original record snapshot to detect changes after opening the draft.
  private var loadedDraftDocument: FileTranscript?
  private var loadedRecordSummary: RecordingSummary?
  // After our own save the list entry differs from the base, and that is not a foreign change.
  private var acceptNextRecordSummary = false

  func selectDraft(_ id: UUID?) {
    guard !draft.isDirty else { return }
    openDraft(id)
    DiagnosticLog.shared.event("history-ui", "draft_selected", "has_selection=\(id != nil)")
  }

  private func openDraft(_ id: UUID?) {
    let document = id.flatMap { load($0) }
    draftOutdated = false
    draftLayoutHash = document.map { SpeakerLayout.hash(of: $0.segments) }
    draft = HistoryDraft(id: id, document: document)
    loadedDraftDocument = document
    loadedRecordSummary = entries.first { $0.id == id }
    acceptNextRecordSummary = false
  }

  // A meeting that ends or grows after it was opened must not be replaced by the old snapshot.
  private func reloadDraftIfStale() {
    guard let id = draft.id, let summary = entries.first(where: { $0.id == id }) else { return }
    guard !acceptNextRecordSummary, let loadedRecordSummary else {
      loadedRecordSummary = summary
      acceptNextRecordSummary = false
      return
    }
    guard summary != loadedRecordSummary else { return }
    guard !draft.isDirty else {
      if recordContentUnchanged(id) {
        self.loadedRecordSummary = summary
      } else {
        draftOutdated = true
      }
      return
    }
    openDraft(id)
    DiagnosticLog.shared.event("history", "draft_refreshed", "reason=record_changed")
  }

  private func recordContentUnchanged(_ id: UUID) -> Bool {
    guard let base = loadedDraftDocument, let stored = try? history.load(id) else { return false }
    return stored == base
  }

  func renameDraftSpeaker(_ id: String, name: String) {
    draft.renameSpeaker(id, name: name)
  }

  func editDraftSegment(_ index: Int, text: String) {
    draft.editSegment(index, text: text)
  }

  @discardableResult func saveDraft() -> Bool {
    guard draft.isDirty else { return true }
    do {
      guard try history.saveDraft(draft, expecting: loadedDraftDocument) else { return false }
      draft.markSaved()
      loadedDraftDocument = draft.document
      acceptNextRecordSummary = true
      clearActionFailure(.draft)
      reload()
      DiagnosticLog.shared.event("history-ui", "draft_saved")
      return true
    } catch let error as RecordingStorageError where error.kind == .conflict {
      DiagnosticLog.shared.event("history", "draft_save_blocked", "reason=record_changed")
      fail(.draft, L10n.text("history.record-changed-while-open"))
      return false
    } catch {
      DiagnosticLog.shared.event("history", "update_failed", "error_type=\(type(of: error))")
      fail(.draft, L10n.text("history.could-not-save-changes", L10n.error(error)))
      return false
    }
  }

  func discardDraft() {
    let id = draft.id
    draft = HistoryDraft()
    selectDraft(id)
    DiagnosticLog.shared.event("history-ui", "draft_discarded")
  }

  private let history: RecordingHistory

  init(history: RecordingHistory, audio: HistoryPlaybackController = HistoryPlaybackController()) {
    self.history = history
    self.audio = audio
    // The slider observes position updates. Redraw the list only when playback starts or stops.
    playbackStateSubscription = audio.$playingRecordID.removeDuplicates().dropFirst()
      .sink { [weak self] _ in self?.objectWillChange.send() }
    reload()
  }

  private var historyLoadRevision = 0
  private var lastHistoryToken: HistoryChangeToken?
  private var maintenanceRunning = false
  private var historyReadFailure: String?
  private enum FailureSource { case draft, save, delete, clear, rename }
  private var operationFailure: (source: FailureSource, message: String)?

  private func fail(_ source: FailureSource, _ message: String) {
    error = message
    operationFailure = (source, message)
  }

  private func clearActionFailure(_ source: FailureSource) {
    guard let failure = operationFailure, failure.source == source else { return }
    if error == failure.message { error = nil }
    operationFailure = nil
  }

  // SQLite reads and audio pruning stalled the main thread for up to 2.4 s.
  func reload() {
    historyLoadRevision += 1
    let current = historyLoadRevision
    let history = history
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result { try history.recentSnapshot() }
      }.value
      guard current == historyLoadRevision else { return }
      switch result {
      case .success(let snapshot):
        lastHistoryToken = snapshot.token
        if entries != snapshot.entries { entries = snapshot.entries }
        reloadDraftIfStale()
        if error == historyReadFailure, error != nil { error = nil }
        historyReadFailure = nil
        DiagnosticLog.shared.event("history", "reload", "count=\(snapshot.entries.count)")
      case .failure(let error):
        DiagnosticLog.shared.event("history", "reload_failed", "error_type=\(type(of: error))")
        let message = L10n.text("history.could-not-read-history", L10n.error(error))
        historyReadFailure = message
        self.error = message
      }
    }
  }

  func reportSaveFailure(_ error: Error, category: RecordingCategory) {
    DiagnosticLog.shared.event(
      "history", "save_failed", "category=\(category.rawValue) error_type=\(type(of: error))")
    fail(.save, L10n.text("history.could-not-save-the-record", L10n.error(error)))
  }

  func didSaveHistory() {
    clearActionFailure(.save)
    reload()
  }

  func load(_ id: UUID) -> FileTranscript? {
    do {
      let result = try history.load(id)
      error = nil
      return result
    } catch {
      DiagnosticLog.shared.event("history", "load_failed", "error_type=\(type(of: error))")
      self.error = L10n.text("history.could-not-open-the-record", L10n.error(error))
      return nil
    }
  }

  @discardableResult func rename(_ id: UUID, to title: String) -> Bool {
    guard activeDictationID() != id else {
      fail(.rename, L10n.text("history.dictation-recording-now"))
      return false
    }
    do {
      let stored = try history.rename(id, to: title)
      clearActionFailure(.rename)
      if let index = entries.firstIndex(where: { $0.id == id }) {
        let old = entries[index]
        entries[index] = RecordingSummary(
          id: old.id, category: old.category, title: stored, createdAt: old.createdAt,
          duration: old.duration, preview: old.preview, segmentCount: old.segmentCount,
          complete: old.complete, interrupted: old.interrupted, updatedAt: Date())
      }
      reload()
      DiagnosticLog.shared.event("history-ui", "record_renamed")
      return true
    } catch {
      DiagnosticLog.shared.event("history", "rename_failed", "error_type=\(type(of: error))")
      fail(.rename, L10n.text("history.could-not-rename", L10n.error(error)))
      return false
    }
  }

  func delete(_ id: UUID) {
    guard activeDictationID() != id else {
      fail(.delete, L10n.text("history.dictation-recording-now"))
      return
    }
    do {
      try history.delete(id)
      clearActionFailure(.delete)
      reload()
    } catch {
      DiagnosticLog.shared.event("history", "delete_failed", "error_type=\(type(of: error))")
      fail(.delete, L10n.text("history.could-not-delete-the-record", L10n.error(error)))
    }
  }

  func clear(category: RecordingCategory? = nil) {
    guard activeDictationID() == nil || (category != nil && category != .dictation) else {
      fail(.clear, L10n.text("history.dictation-recording-now"))
      return
    }
    do {
      try history.clear(category: category)
      clearActionFailure(.clear)
      reload()
    } catch {
      DiagnosticLog.shared.event("history", "clear_failed", "error_type=\(type(of: error))")
      fail(.clear, L10n.text("history.could-not-clear-history", L10n.error(error)))
    }
  }

  /// Nil until the first count is ready or when it failed.
  @Published private(set) var audioUsage: AudioStorageUsage?
  @Published private(set) var audioUsageFailed = false
  @Published private(set) var removingAudio = false
  @Published private(set) var audioRemovalError: String?
  private var audioUsageRevision = 0

  // Read directory sizes on a background queue to keep Settings responsive.
  func reloadAudioStorageUsage() {
    audioUsageRevision += 1
    let current = audioUsageRevision
    let history = history
    Task {
      let result = await Task.detached(priority: .utility) {
        Result { try history.audioUsage() }
      }.value
      guard current == audioUsageRevision else { return }
      switch result {
      case .success(let usage):
        audioUsage = usage
        audioUsageFailed = false
      case .failure(let error):
        DiagnosticLog.shared.event(
          "history-audio", "usage_failed", "error_type=\(type(of: error))")
        audioUsageFailed = true
      }
    }
  }

  func clearSavedAudio() {
    guard !removingAudio else { return }
    removingAudio = true
    audioRemovalError = nil
    audio.stop(reason: .stopped)
    let history = history
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result { try history.clearSavedAudio(active: { HistoryAudioFile.active }) }
      }.value
      removingAudio = false
      switch result {
      case .success(let removal):
        DiagnosticLog.shared.event(
          "history-audio", "removed_all",
          "files=\(removal.files) mb=\(DiagnosticFields.megabytes(removal.bytes)) "
            + "skipped_active=\(removal.skippedActive)")
        if !draft.isDirty { openDraft(draft.id) }
      case .failure(let error):
        DiagnosticLog.shared.event(
          "history-audio", "remove_all_failed", DiagnosticFields.error(error))
        audioRemovalError = L10n.text("settings.could-not-delete-audio", L10n.error(error))
      }
      reloadAudioStorageUsage()
    }
  }

  func prune() {
    guard !maintenanceRunning else { return }
    maintenanceRunning = true
    let history = history
    let revision = historyLoadRevision
    Task {
      let result = await Task.detached(priority: .utility) {
        Result { try history.maintain() }
      }.value
      maintenanceRunning = false
      guard revision == historyLoadRevision else { return }
      switch result {
      case .success(let token):
        if token == nil || token != lastHistoryToken || historyReadFailure != nil { reload() }
      case .failure:
        reload()
      }
    }
  }
}
