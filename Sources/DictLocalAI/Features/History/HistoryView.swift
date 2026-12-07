import AppKit
import DictCore
import ServiceManagement
import SwiftUI

struct HistoryView: View {
  @ObservedObject var store: HistoryStore
  @ObservedObject var meeting: MeetingSession
  @ObservedObject var dictation: DictationSession
  @EnvironmentObject var speakerLinks: SpeakerLinksModel
  @EnvironmentObject var voiceSamples: HistoryVoiceSampleModel
  @State private var filter: Filter = .all
  @State private var deleteTarget: UUID?
  @State private var renameTarget: UUID?
  @State private var renameText = ""
  @State private var confirmClear = false
  @State private var notice = ""
  @State private var pendingChange: PendingHistoryChange?
  @State private var keyboardMonitor = HistoryKeyboardMonitor()

  private enum PendingHistoryChange {
    case selection(UUID?)
    case filter(Filter)
    case delete(UUID?)
    case clear
  }

  private enum Filter: String, CaseIterable, Identifiable {
    case all
    case dictation
    case meeting
    case file
    var id: Self { self }

    var title: String {
      switch self {
      case .all: L10n.text("history.all")
      case .dictation: L10n.text("menu.dictation-label")
      case .meeting: L10n.text("menu.meetings-label")
      case .file: L10n.text("menu.files-label")
      }
    }

    var category: RecordingCategory? {
      switch self {
      case .all: nil
      case .dictation: .dictation
      case .meeting: .meeting
      case .file: .file
      }
    }
  }

  private var visible: [RecordingSummary] {
    store.entries.filter { filter.category == nil || $0.category == filter.category }
  }

  private var selected: RecordingSummary? {
    store.entries.first { $0.id == store.draftID }
  }

  private var linkContext: SpeakerLinkContext? { store.linkContext }

  private var currentMeetingIsSelected: Bool {
    meeting.running && meeting.selectedMeeting == store.draftID && store.draftID != nil
  }

  private func isRecordingDictation(_ id: UUID?) -> Bool {
    id != nil && dictation.recordID == id
  }

  private var activeRecordIsSelected: Bool {
    currentMeetingIsSelected || isRecordingDictation(store.draftID)
  }

  private func transcriptView(_ document: FileTranscript, category: RecordingCategory)
    -> some View
  {
    let readOnly = category == .dictation || currentMeetingIsSelected
    return TranscriptResultView(
      transcript: document, usageScreen: .history, editable: !readOnly,
      rename: { id, name in store.renameDraftSpeaker(id, name: name) },
      editText: readOnly ? nil : { index, text in store.editDraftSegment(index, text: text) },
      playFromTimestamp: store.audio.fileURL(audioFile: document.audioFile) == nil
        ? nil
        : { start in
          if let id = store.draftID {
            playHistoryAudio(id: id, document: document, from: start)
          }
        },
      profileNames: speakerLinks.profileNames(typed: document.speakerNames, shownOn: linkContext),
      speakerExtras: activeRecordIsSelected
        ? nil
        : { slot in
          AnyView(
            SpeakerLinkRow(
              model: speakerLinks, slot: slot, context: linkContext,
              typedName: document.speakerNames[slot] ?? "", samples: voiceSamples,
              sampleSource: SpeakerSampleSource(
                audio: HistoryVoiceSample.Audio(
                  system: store.audio.fileURL(audioFile: document.audioFile),
                  microphone: store.audio.fileURL(audioFile: document.ownVoiceAudioFile),
                  isDictation: category == .dictation),
                segments: document.segments)))
        })
  }

  var body: some View {
    GeometryReader { viewport in
      VStack(alignment: .leading, spacing: DesignTokens.Spacing.m) {
        HStack {
          VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
            WorkspaceHeader(
              title: L10n.text("menu.history-label"),
              subtitle: L10n.text("history.browse-saved-dictation-meetings-and"))
          }
          Spacer()
          Button {
            UsageTelemetry.action(.history, .refreshHistory)
            store.reload()
          } label: {
            Label(L10n.text("history.refresh"), systemImage: "arrow.clockwise")
          }
          .help(L10n.text("history.refresh-history"))
          Button(L10n.text("history.clear"), role: .destructive) {
            UsageTelemetry.action(.history, .clearHistoryPrompt)
            requestHistoryChange(.clear)
          }
          .disabled(visible.isEmpty || meeting.running || dictation.recordID != nil)
        }
        ViewThatFits(in: .horizontal) {
          HStack(spacing: DesignTokens.Spacing.xs) {
            historyFilter
            Spacer(minLength: DesignTokens.Spacing.xs)
            historyPlaybackButton
            historyPlaybackSlider(compact: false)
            historyActionMenu
          }
          .fixedSize(horizontal: true, vertical: false)
          VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            historyFilter
            HStack {
              Spacer(minLength: 0)
              historyPlaybackButton
              historyActionMenu
            }
            historyPlaybackSlider(compact: true)
          }
        }
        .accessibilityIdentifier("history-filter-toolbar")

        if let error = store.error {
          Text(error).font(AppStyle.caption).foregroundStyle(.red)
        }
        if !notice.isEmpty {
          Text(notice).font(AppStyle.caption).foregroundStyle(.secondary)
        }

        if visible.isEmpty {
          VStack(spacing: DesignTokens.Spacing.s) {
            AppEmptyState(
              title: store.entries.isEmpty
                ? L10n.text("history.no-records")
                : L10n.text("history.no-records-in-this-category"),
              symbol: "clock.arrow.circlepath",
              message: store.entries.isEmpty
                ? L10n.text("history.dictation-meetings-and-transcribed-files")
                : L10n.text("history.records-in-history-change-the", Int64(store.entries.count))
            )
            if !store.entries.isEmpty {
              Button(L10n.text("history.show-all-records")) { requestHistoryChange(.filter(.all)) }
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          HStack(spacing: DesignTokens.Spacing.none) {
            List(
              visible,
              selection: Binding<UUID?>(
                get: { store.draftID },
                set: { requestHistoryChange(.selection($0)) })
            ) { entry in
              VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                HStack(spacing: DesignTokens.Spacing.xs) {
                  Image(systemName: symbol(for: entry.category))
                    .foregroundStyle(.secondary)
                  Text(entry.title).lineLimit(1).font(.subheadline.weight(.medium))
                }
                if isRecordingDictation(entry.id) {
                  Text(L10n.text("history.dictation-recording-now"))
                    .font(AppStyle.caption).foregroundStyle(.red)
                }
                Text(entry.createdAt, format: .dateTime.day().month(.abbreviated).hour().minute())
                  .font(AppStyle.caption).foregroundStyle(.secondary)
                Text(
                  L10n.text(
                    "history.record-summary", "\(FileTranscript.time(entry.duration))",
                    "\(entry.segmentCount)")
                )
                .font(AppStyle.caption).foregroundStyle(.tertiary)
                if !entry.preview.isEmpty {
                  Text(entry.preview)
                    .lineLimit(2)
                    .font(AppStyle.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .padding(.vertical, DesignTokens.Spacing.xxs)
              .tag(entry.id)
              .contextMenu {
                Button(L10n.text("history.rename")) { startRename(entry) }
                  .disabled(!canRename(entry))
              }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(
              DesignTokens.Colors.surface,
              in: RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous)
            )
            .clipShape(
              RoundedRectangle(cornerRadius: DesignTokens.Radius.panel, style: .continuous)
            )
            .padding(DesignTokens.Spacing.xs)
            .frame(width: DesignTokens.Layout.historySidebarIdealWidth)
            .accessibilityIdentifier("history-entries-list")

            Divider()
              .padding(.vertical, DesignTokens.Spacing.xs)

            Group {
              if let document = store.draftDocument, let selected {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.s) {
                  HStack {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
                      HStack(spacing: DesignTokens.Spacing.xs) {
                        Text(selected.title).font(AppStyle.section).lineLimit(2)
                          .onTapGesture { if canRename(selected) { startRename(selected) } }
                        Button {
                          startRename(selected)
                        } label: {
                          Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!canRename(selected))
                        .help(L10n.text("history.rename"))
                        .accessibilityLabel(L10n.text("history.rename"))
                        .accessibilityIdentifier("history-rename")
                      }
                      Text(
                        "\(label(for: selected.category)) · \(FileTranscript.time(document.duration))"
                      )
                      .font(AppStyle.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                  }
                  if isRecordingDictation(selected.id) {
                    Text(L10n.text("history.dictation-recording-now"))
                      .font(AppStyle.caption).foregroundStyle(.red)
                      .accessibilityIdentifier("history-recording-note")
                  }
                  if document.interrupted == true {
                    Text(
                      L10n.text(
                        selected.category == .dictation
                          ? "history.dictation-interrupted" : "history.meeting-interrupted",
                        FileTranscript.time(document.processedUntil))
                    )
                    .font(AppStyle.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("history-interrupted-note")
                  }
                  transcriptView(document, category: selected.category)

                }
                .padding(DesignTokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
              } else {
                AppEmptyState(
                  title: L10n.text("history.select-a-record"), symbol: "text.alignleft",
                  message:
                    L10n.text("history.view-edit-copy-or-export")
                )
              }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .padding(AppStyle.pagePadding)
      .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onAppear {
      store.reload()
      keyboardMonitor.start(
        playing: { store.draftID.map(store.audio.isPlaying) ?? false },
        jump: { delta in
          guard let id = store.draftID, let document = store.draftDocument else { return }
          let target = store.audio.position + delta
          do {
            try store.audio.seek(
              id: id, audioFile: document.audioFile,
              microphone: HistoryMicrophoneTrack(document: document), to: target)
          } catch {
            notice = L10n.text("history.could-not-play", L10n.error(error))
          }
        })
    }
    .onDisappear {
      keyboardMonitor.stop()
      store.audio.stop(reason: .viewClosed)
    }
    .onChange(of: store.draftID) { _, _ in store.audio.stop(reason: .switched) }
    .task(id: linkContext) { await speakerLinks.show(recording: store.draftID) }
    .onReceive(NotificationCenter.default.publisher(for: .recordingStoreDidChange)) { _ in
      store.reload()
    }
    .onReceive(NotificationCenter.default.publisher(for: .speakerSuggestionsDidChange)) { _ in
      Task { await speakerLinks.refreshLinks() }
    }
    .confirmationDialog(
      L10n.text("history.unsaved-changes"),
      isPresented: Binding(
        get: { pendingChange != nil },
        set: { if !$0 { pendingChange = nil } })
    ) {
      Button(L10n.text("history.save-and-continue")) { resolveHistoryChange(save: true) }
      Button(L10n.text("history.continue-without-saving"), role: .destructive) {
        resolveHistoryChange(save: false)
      }
      Button(L10n.text("menu.cancel"), role: .cancel) { pendingChange = nil }
    } message: {
      Text(L10n.text("history.save-or-discard-your-transcript"))
    }
    .confirmationDialog(L10n.text("history.clear-history"), isPresented: $confirmClear) {
      Button(L10n.text("history.delete-records", "\(filter.title)"), role: .destructive) {
        UsageTelemetry.action(.history, .clearHistoryConfirm)
        store.clear(category: filter.category)
        store.discardDraft()
        store.selectDraft(nil)
      }
    } message: {
      Text(L10n.text("history.this-deletion-is-permanent-original"))
    }
    .alert(
      L10n.text("history.rename-record"),
      isPresented: Binding(
        get: { renameTarget != nil },
        set: { if !$0 { renameTarget = nil } })
    ) {
      TextField(L10n.text("history.title-field"), text: $renameText)
        .accessibilityIdentifier("history-rename-field")
      Button(L10n.text("menu.cancel"), role: .cancel) { renameTarget = nil }
      Button(L10n.text("menu.save")) {
        UsageTelemetry.action(.history, .renameEntryConfirm)
        if let renameTarget { store.rename(renameTarget, to: renameText) }
        renameTarget = nil
      }
    } message: {
      Text(L10n.text("history.rename-message"))
    }
    .alert(
      L10n.text("history.delete-this-record"),
      isPresented: Binding(
        get: { deleteTarget != nil },
        set: { if !$0 { deleteTarget = nil } }
      )
    ) {
      Button(L10n.text("menu.cancel"), role: .cancel) { deleteTarget = nil }
      Button(L10n.text("history.delete"), role: .destructive) {
        UsageTelemetry.action(.history, .deleteEntryConfirm)
        if let deleteTarget { store.delete(deleteTarget) }
        deleteTarget = nil
        store.discardDraft()
        store.selectDraft(nil)
      }
    } message: {
      Text(L10n.text("history.this-record-s-text-and"))
    }
  }

  private var historyFilter: some View {
    Picker(
      L10n.text("history.category"),
      selection: Binding(
        get: { filter },
        set: { proposed in requestHistoryChange(.filter(proposed)) })
    ) {
      ForEach(Filter.allCases) { option in
        Text(option.title).tag(option)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .fixedSize(horizontal: true, vertical: false)
    .accessibilityLabel(L10n.text("history.history-filter"))
  }

  @ViewBuilder
  private var historyPlaybackButton: some View {
    if let document = store.draftDocument, let id = store.draftID, selected != nil,
      store.audio.fileURL(audioFile: document.audioFile) != nil
    {
      let playing = store.audio.isPlaying(id)
      let title = playing ? L10n.text("history.stop") : L10n.text("history.listen")
      Button {
        toggleHistoryPlayback(id: id, document: document)
      } label: {
        Label(title, systemImage: playing ? "stop.fill" : "play.fill")
      }
      .accessibilityIdentifier("history-listen")
      .help(title)
      .fixedSize()
    }
  }

  @ViewBuilder
  private func historyPlaybackSlider(compact: Bool) -> some View {
    if let document = store.draftDocument, let id = store.draftID, selected != nil,
      store.audio.fileURL(audioFile: document.audioFile) != nil
    {
      HistoryPlaybackSlider(
        player: store.audio, id: id, recordDuration: document.duration, compact: compact
      ) { time in
        do {
          try store.audio.seek(
            id: id, audioFile: document.audioFile,
            microphone: HistoryMicrophoneTrack(document: document), to: time)
        } catch {
          notice = L10n.text("history.could-not-play", L10n.error(error))
        }
      }
    }
  }

  private var historyActionMenu: some View {
    Menu(L10n.text("history.record-actions")) {
      if let document = store.draftDocument, selected != nil {
        Button(L10n.text("menu.copy")) {
          UsageTelemetry.action(.history, .copyTranscript)
          TextInsertion.copy(shownDocument(document).plainText)
        }
        Button("TXT…") { export(shownDocument(document), format: "txt") }
        Button("JSON…") { export(shownDocument(document), format: "json") }
        if store.draftDirty {
          Button(L10n.text("menu.save")) { _ = store.saveDraft() }
            .disabled(activeRecordIsSelected)
        }
        Button(L10n.text("history.delete"), role: .destructive) {
          requestHistoryChange(.delete(store.draftID))
        }
        .disabled(activeRecordIsSelected)
      }
    }
    .disabled(store.draftDocument == nil || selected == nil)
    .accessibilityIdentifier("history-record-actions")
  }

  private func canRename(_ entry: RecordingSummary) -> Bool {
    entry.canRename && !(meeting.running && meeting.selectedMeeting == entry.id)
      && !isRecordingDictation(entry.id)
  }

  private func startRename(_ entry: RecordingSummary) {
    guard canRename(entry) else { return }
    UsageTelemetry.action(.history, .renameEntryPrompt)
    renameText = entry.title
    renameTarget = entry.id
  }

  private func requestHistoryChange(_ change: PendingHistoryChange) {
    if UnsavedEditPolicy.requiresConfirmation(dirty: store.draftDirty, changesContext: true) {
      pendingChange = change
      DiagnosticLog.shared.event("history-ui", "unsaved_change_prompted")
    } else {
      applyHistoryChange(change)
    }
  }

  private func applyHistoryChange(_ change: PendingHistoryChange) {
    switch change {
    case .selection(let id):
      UsageTelemetry.action(.history, .selectEntry)
      store.selectDraft(id)
    case .filter(let next):
      filter = next
      store.selectDraft(nil)
      DiagnosticLog.shared.event(
        "history-ui", "filter_changed", "category=\(next.category?.rawValue ?? "all")")
    case .delete(let id):
      deleteTarget = id
    case .clear:
      confirmClear = true
    }
  }

  private func resolveHistoryChange(save: Bool) {
    guard let pendingChange else { return }
    if save {
      guard store.saveDraft() else { return }
    } else {
      store.discardDraft()
    }
    self.pendingChange = nil
    applyHistoryChange(pendingChange)
  }

  private func toggleHistoryPlayback(id: UUID, document: FileTranscript) {
    do {
      try store.audio.toggle(
        id: id, audioFile: document.audioFile,
        microphone: HistoryMicrophoneTrack(document: document))
    } catch {
      notice = L10n.text("history.could-not-play", L10n.error(error))
    }
  }

  private func playHistoryAudio(id: UUID, document: FileTranscript, from time: Double) {
    do {
      try store.audio.play(
        id: id, audioFile: document.audioFile,
        microphone: HistoryMicrophoneTrack(document: document),
        from: time)
    } catch {
      notice = L10n.text("history.could-not-play", L10n.error(error))
    }
  }

  private func shownDocument(_ document: FileTranscript) -> FileTranscript {
    document.showingProfileNames(
      speakerLinks.profileNames(typed: document.speakerNames, shownOn: linkContext))
  }

  private func export(_ transcript: FileTranscript, format: String) {
    let base =
      RecordingTitle.fileBasename(selected?.title ?? "")
      ?? URL(fileURLWithPath: transcript.source).deletingPathExtension().lastPathComponent
    do {
      if let url = try TranscriptExporter.save(transcript, format: format, basename: base) {
        notice = L10n.text("dictation.saved", "\(url.lastPathComponent)")
      }
    } catch { notice = L10n.text("history.export-failed", L10n.error(error)) }
  }

  private func label(for category: RecordingCategory) -> String {
    switch category {
    case .dictation: L10n.text("menu.dictation-label")
    case .meeting: L10n.text("history.meeting")
    case .file: L10n.text("history.file")
    }
  }

  private func symbol(for category: RecordingCategory) -> String {
    switch category {
    case .dictation: "mic"
    case .meeting: "person.2.wave.2"
    case .file: "doc.text"
    }
  }
}
