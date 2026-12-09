import AppKit
import DictCore
import DictStorage
import SwiftUI
import UniformTypeIdentifiers

struct PeopleView: View {
  @ObservedObject var model: PeopleModel
  @ObservedObject var sampleImport: VoiceSampleImportModel
  @ObservedObject var rematch: HistoryRematchModel
  @ObservedObject var preferences: Preferences
  let recordingActive: Bool
  let openModels: () -> Void
  @State private var newName = ""
  @State private var query = ""
  @State private var deleting: PersonRow?
  @State private var merging: PersonRow?

  private var canAdd: Bool {
    !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.busy
  }

  var body: some View {
    SettingsFormPage(
      title: L10n.text("people.title"), subtitle: L10n.text("people.subtitle")
    ) {
      SettingsSection(L10n.text("people.add-section")) {
        HStack {
          TextField(L10n.text("people.name-placeholder"), text: $newName)
            .onSubmit(add)
            .accessibilityIdentifier("people-new-name")
          Button(L10n.text("people.add"), action: add)
            .disabled(!canAdd)
            .accessibilityIdentifier("people-add")
        }
        if !model.hasSelf {
          Button(L10n.text("people.add-me")) {
            Task { await model.addSelf(name: L10n.text("people.me-default-name")) }
          }
          .disabled(model.busy)
          .accessibilityIdentifier("people-add-me")
          Text(L10n.text("people.add-me-hint")).font(AppStyle.caption).foregroundStyle(.secondary)
        }
      }
      SettingsSection(L10n.text("people.list-section")) { list }
      SettingsSection(L10n.text("people.auto-name-section")) {
        SettingsToggleRow(
          title: L10n.text("people.auto-name"), isOn: $preferences.nameSpeakersAutomatically,
          identifier: "people-auto-name")
        Text(L10n.text("people.auto-name-hint")).font(AppStyle.caption).foregroundStyle(.secondary)
      }
      SettingsSection(L10n.text("people.rematch-section")) {
        HistoryRematchControls(model: rematch, recordingActive: recordingActive)
      }
      Text(L10n.text("people.privacy-note")).font(AppStyle.caption).foregroundStyle(.secondary)
      if let failure = model.failure {
        Text(failure).font(AppStyle.caption).foregroundStyle(.red)
          .accessibilityIdentifier("people-error")
      }
    }
    .task {
      await model.reload()
      await rematch.refreshAvailability()
    }
    .onChange(of: model.rows) { _, _ in Task { await rematch.refreshAvailability() } }
    .sheet(item: $deleting) { DeletePersonSheet(model: model, row: $0) }
    .sheet(item: $merging) { MergePersonSheet(model: model, source: $0) }
    .sheet(isPresented: Binding(get: { sampleImport.phase != .idle }, set: { _ in })) {
      ImportSampleSheet(model: sampleImport, openModels: openModels)
    }
  }

  private func importSamples(_ row: PersonRow) {
    sampleImport.begin(person: row.id, name: row.name, isSelf: row.isSelf)
  }

  @ViewBuilder private var list: some View {
    let visible = PeopleModel.visibleRows(model.rows, query: query)
    if !model.rows.isEmpty {
      TextField(L10n.text("people.search"), text: $query)
        .accessibilityIdentifier("people-search")
    }
    if !model.loaded {
      ProgressView().accessibilityIdentifier("people-loading")
    } else if model.rows.isEmpty {
      Text(L10n.text("people.empty")).foregroundStyle(.secondary)
        .accessibilityIdentifier("people-empty")
    } else if visible.isEmpty {
      Text(L10n.text("people.no-match")).foregroundStyle(.secondary)
    }
    ForEach(visible) { row in
      PersonRowView(
        model: model, row: row, onImport: { importSamples(row) }, onDelete: { deleting = row },
        onMerge: { merging = row },
        canMerge: row.canBeMerged && model.rows.count > 1)
      if row.id != visible.last?.id { Divider() }
    }
  }

  private func add() {
    guard canAdd else { return }
    let name = newName
    Task { if await model.addPerson(name: name) { newName = "" } }
  }
}

private struct HistoryRematchControls: View {
  @ObservedObject var model: HistoryRematchModel
  let recordingActive: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
      Text(L10n.text("people.rematch-hint")).font(AppStyle.caption).foregroundStyle(.secondary)
      HStack(spacing: DesignTokens.Spacing.xs) {
        Button(L10n.text("people.rematch-button")) { Task { await model.preview() } }
          .disabled(!model.canStart(recording: recordingActive))
          .accessibilityIdentifier("people-rematch")
        if model.isRunning {
          ProgressView().controlSize(.small)
          Button(L10n.text("people.cancel")) { model.cancel() }
            .accessibilityIdentifier("people-rematch-cancel")
        }
      }
      if !model.hasProfiles {
        note("people.rematch-needs-profile")
      } else if recordingActive {
        note("people.rematch-recording")
      }
      status
    }
  }

  private func note(_ key: String) -> some View {
    Text(L10n.text(key)).font(AppStyle.caption).foregroundStyle(.secondary)
  }

  @ViewBuilder private var status: some View {
    if let progress = model.progress, model.isRunning {
      Text(L10n.text("people.rematch-progress", progress.done, progress.total))
        .font(AppStyle.caption).foregroundStyle(.secondary)
    }
    switch model.phase {
    case .idle: EmptyView()
    case .previewing, .applying:
      note("people.rematch-running")
    case .confirming(let changes):
      if changes == 0 {
        note("people.rematch-no-changes")
        Button(L10n.text("people.import-close")) { model.dismiss() }
          .accessibilityIdentifier("people-rematch-close")
      } else {
        Text(L10n.text("people.rematch-confirm", changes)).font(AppStyle.caption)
          .accessibilityIdentifier("people-rematch-confirm-text")
        HStack(spacing: DesignTokens.Spacing.xs) {
          Button(L10n.text("people.rematch-apply")) { Task { await model.confirm() } }
            .disabled(!model.canConfirm(recording: recordingActive))
            .accessibilityIdentifier("people-rematch-apply")
          Button(L10n.text("people.cancel")) { model.dismiss() }
        }
      }
    case .done(let changes):
      Text(L10n.text("people.rematch-done", changes)).font(AppStyle.caption)
        .accessibilityIdentifier("people-rematch-done")
    case .cancelled(let written):
      Text(L10n.text("people.rematch-cancelled", written)).font(AppStyle.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("people-rematch-cancelled")
    case .failed(let message):
      Text(message).font(AppStyle.caption).foregroundStyle(.red)
        .accessibilityIdentifier("people-rematch-error")
    }
  }
}

private struct PersonRowView: View {
  @ObservedObject var model: PeopleModel
  let row: PersonRow
  let onImport: () -> Void
  let onDelete: () -> Void
  let onMerge: () -> Void
  let canMerge: Bool
  @State private var renaming = false
  @State private var draft = ""
  @State private var revoking: SampleRow?

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
      header
      SettingsToggleRow(
        title: L10n.text("people.enabled"),
        isOn: Binding(
          get: { row.enabled },
          set: { value in Task { await model.setEnabled(row.id, value) } })
      )
      .disabled(model.busy)
      if row.isSelf {
        Text(L10n.text(row.voiceConfirmed ? "people.me-confirmed" : "people.me-unconfirmed"))
          .font(AppStyle.caption).foregroundStyle(.secondary)
      }
      samples
      readiness
      actions
    }
    .padding(.vertical, DesignTokens.Spacing.xxs)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("people-row-\(row.name)")
  }

  @ViewBuilder private var header: some View {
    if renaming {
      HStack {
        TextField(L10n.text("people.name-placeholder"), text: $draft)
          .onSubmit(saveName)
          .accessibilityIdentifier("people-rename-field")
        Button(L10n.text("people.save"), action: saveName)
          .disabled(model.busy)
          .accessibilityIdentifier("people-rename-save")
        Button(L10n.text("people.cancel")) { renaming = false }
      }
    } else {
      HStack(spacing: DesignTokens.Spacing.s) {
        Text(row.name).font(AppStyle.body)
        if row.isSelf {
          Text(L10n.text("people.me-badge")).font(AppStyle.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  @ViewBuilder private var samples: some View {
    Text(L10n.text("people.samples")).font(AppStyle.caption).foregroundStyle(.secondary)
    if row.samples.isEmpty {
      Text(L10n.text("people.no-samples")).font(AppStyle.caption)
        .accessibilityIdentifier("people-no-samples")
    }
    ForEach(row.samples) { sample in
      HStack {
        Text(
          L10n.text(
            "people.sample-line", sourceTitle(sample.source), Int64(sample.seconds.rounded()),
            sample.createdAt.formatted(date: .abbreviated, time: .omitted))
        )
        .font(AppStyle.caption)
        Spacer(minLength: DesignTokens.Spacing.xs)
        Button(L10n.text("people.sample-remove"), role: .destructive) { revoking = sample }
          .disabled(model.busy)
      }
    }
    .confirmationDialog(
      L10n.text("people.sample-remove-title"),
      isPresented: Binding(
        get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
      presenting: revoking
    ) { sample in
      Button(L10n.text("people.sample-remove"), role: .destructive) {
        Task { await model.revokeSample(sample.id) }
      }
    } message: { _ in
      Text(L10n.text("people.sample-remove-message"))
    }
  }

  @ViewBuilder private var readiness: some View {
    switch row.readiness {
    case .ready:
      EmptyView()
    case .needsMore(let samples, let seconds):
      Text(L10n.text("people.needs-more", Int64(samples), Int64(seconds.rounded(.up))))
        .font(AppStyle.caption).foregroundStyle(.secondary)
        .accessibilityIdentifier("people-needs-more")
    case .invalidPolicy:
      EmptyView()
    }
  }

  private var actions: some View {
    HStack {
      Button(L10n.text("people.import"), action: onImport)
        .disabled(model.busy)
        .accessibilityIdentifier("people-import-\(row.name)")
      Button(L10n.text("people.rename")) {
        draft = row.name
        renaming = true
      }
      .accessibilityIdentifier("people-rename-\(row.name)")
      Button(L10n.text("people.merge"), action: onMerge)
        .disabled(!canMerge || model.busy)
        .accessibilityIdentifier("people-merge-\(row.name)")
      Spacer(minLength: DesignTokens.Spacing.xs)
      Button(L10n.text("people.delete"), role: .destructive, action: onDelete)
        .disabled(model.busy)
        .accessibilityIdentifier("people-delete-\(row.name)")
    }
  }

  private func saveName() {
    let name = draft
    Task { if await model.rename(row.id, to: name) { renaming = false } }
  }

  private func sourceTitle(_ source: SampleSource) -> String {
    switch source {
    case .microphone: L10n.text("people.source-microphone")
    case .fileRange: L10n.text("people.source-file")
    case .historyTurns: L10n.text("people.source-history")
    }
  }
}

private struct DeletePersonSheet: View {
  @ObservedObject var model: PeopleModel
  let row: PersonRow
  @Environment(\.dismiss) private var dismiss
  @State private var removeNames = false

  private var linked: Int? {
    model.deletionPreview.flatMap { $0.person == row.id ? $0.recordings : nil }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.m) {
      Text(L10n.text("people.delete-title", row.name)).font(DesignTokens.Typography.section)
      Group {
        if let linked {
          Text(
            linked == 0
              ? L10n.text("people.delete-none-linked")
              : L10n.text("people.delete-linked", Int64(linked))
          )
          .accessibilityIdentifier("people-delete-impact")
        } else if model.previewFailure == nil {
          ProgressView()
        }
      }
      Toggle(L10n.text("people.remove-names"), isOn: $removeNames)
        .accessibilityIdentifier("people-remove-names")
      Text(L10n.text("people.remove-names-hint")).font(AppStyle.caption)
        .foregroundStyle(.secondary)
      DialogErrors(model: model)
      HStack {
        Spacer()
        Button(L10n.text("people.cancel"), role: .cancel) { dismiss() }
        Button(L10n.text("people.delete-confirm"), role: .destructive) {
          Task {
            if await model.confirmDelete(row.id, removeNames: removeNames) == .done { dismiss() }
          }
        }
        .disabled(linked == nil || model.busy)
        .accessibilityIdentifier("people-delete-confirm")
      }
    }
    .padding(DesignTokens.Spacing.l)
    .frame(minWidth: 420)
    .task { await model.loadDeletionPreview(for: row.id) }
    .onDisappear { model.clearPreviews() }
  }
}

private struct MergePersonSheet: View {
  @ObservedObject var model: PeopleModel
  let source: PersonRow
  @Environment(\.dismiss) private var dismiss
  @State private var target: UUID?

  private var targets: [PersonRow] { model.rows.filter { $0.id != source.id } }

  private var validTarget: UUID? {
    target.flatMap { id in targets.contains { $0.id == id } ? id : nil }
  }

  private var conflicts: Int? {
    guard let validTarget else { return nil }
    return model.mergePreview.flatMap {
      $0.source == source.id && $0.target == validTarget ? $0.conflicts : nil
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.m) {
      Text(L10n.text("people.merge-title", source.name)).font(DesignTokens.Typography.section)
      Text(L10n.text("people.merge-explain")).font(AppStyle.caption).foregroundStyle(.secondary)
      Picker(
        L10n.text("people.merge-target"),
        selection: Binding(
          get: { validTarget }, set: { target = $0 }
        )
      ) {
        Text(L10n.text("people.select-profile")).tag(nil as UUID?)
        ForEach(targets) { Text($0.name).tag(Optional($0.id)) }
      }
      .disabled(model.busy)
      .accessibilityIdentifier("people-merge-target")
      if let conflicts, conflicts > 0 {
        Text(L10n.text("people.merge-conflicts", Int64(conflicts)))
          .accessibilityIdentifier("people-merge-conflicts")
      }
      DialogErrors(model: model)
      HStack {
        Spacer()
        Button(L10n.text("people.cancel"), role: .cancel) { dismiss() }
        Button(L10n.text("people.merge-confirm")) {
          guard let target = validTarget else { return }
          Task {
            if await model.confirmMerge(source: source.id, target: target) == .done { dismiss() }
          }
        }
        .disabled(conflicts == nil || model.busy)
        .accessibilityIdentifier("people-merge-confirm")
      }
    }
    .padding(DesignTokens.Spacing.l)
    .frame(minWidth: 420)
    .onAppear { target = targets.first?.id }
    .task(id: validTarget) {
      guard let target = validTarget else { return }
      await model.loadMergePreview(source: source.id, target: target)
    }
    .onDisappear { model.clearPreviews() }
  }
}

private struct DialogErrors: View {
  @ObservedObject var model: PeopleModel

  var body: some View {
    if let message = model.previewFailure ?? model.failure {
      Text(message).font(AppStyle.caption).foregroundStyle(.red)
        .accessibilityIdentifier("people-dialog-error")
    }
  }
}

private struct ImportSampleSheet: View {
  @ObservedObject var model: VoiceSampleImportModel
  let openModels: () -> Void
  @State private var agreed = false

  private var name: String { model.person?.name ?? "" }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.m) {
      Text(L10n.text("people.import-title", name)).font(DesignTokens.Typography.section)
      content
      HStack {
        Spacer()
        switch model.phase {
        case .idle, .checking: EmptyView()
        case .choosing:
          Button(L10n.text("people.cancel"), role: .cancel) { model.close() }
            .accessibilityIdentifier("people-import-cancel")
          Button(L10n.text("people.import-check")) {
            Task { await model.importFiles(consented: agreed) }
          }
          .disabled(!agreed || !model.canImport)
          .accessibilityIdentifier("people-import-start")
        case .done, .failed:
          if model.needsModels {
            Button(L10n.text("people.open-models"), action: openModels)
              .accessibilityIdentifier("people-import-open-models")
          }
          Button(L10n.text("people.import-close")) { model.close() }
            .accessibilityIdentifier("people-import-close")
        }
      }
    }
    .padding(DesignTokens.Spacing.l)
    .frame(minWidth: 460)
    .onAppear { agreed = false }
    .interactiveDismissDisabled()
  }

  private func rangeBinding(
    _ url: URL, _ key: WritableKeyPath<VoiceSampleImportModel.RangeDraft, String>
  ) -> Binding<String> {
    Binding(
      get: { model.range(for: url)[keyPath: key] },
      set: { value in
        var draft = model.range(for: url)
        draft[keyPath: key] = value
        model.setRange(draft, for: url)
      })
  }

  @ViewBuilder private var content: some View {
    switch model.phase {
    case .idle:
      EmptyView()
    case .choosing:
      Text(L10n.text("people.import-prompt")).font(AppStyle.caption).foregroundStyle(.secondary)
      Button(L10n.text("people.import-choose")) { model.choose(SampleFilePicker.pick()) }
        .accessibilityIdentifier("people-import-choose")
      if !model.files.isEmpty {
        Text(L10n.text("people.range-hint")).font(AppStyle.caption).foregroundStyle(.secondary)
      }
      ForEach(model.files, id: \.self) { url in
        VStack(alignment: .leading) {
          Text(url.lastPathComponent).font(AppStyle.caption)
          HStack {
            TextField(L10n.text("people.range-start"), text: rangeBinding(url, \.start))
              .accessibilityIdentifier("people-range-start")
            TextField(L10n.text("people.range-end"), text: rangeBinding(url, \.end))
              .accessibilityIdentifier("people-range-end")
          }
          if !model.range(for: url).isValid {
            Text(L10n.text("people.range-invalid")).font(AppStyle.caption).foregroundStyle(.red)
          }
        }
      }
      Text(
        L10n.text(
          model.person?.isSelf == true
            ? "people.enroll-consent-self" : "people.enroll-consent-other")
      )
      .font(AppStyle.caption)
      Toggle(L10n.text("people.enroll-agree"), isOn: $agreed)
        .accessibilityIdentifier("people-import-agree")
    case .checking:
      ProgressView(L10n.text("people.enroll-checking"))
        .accessibilityIdentifier("people-import-checking")
    case .done(let results):
      ForEach(results) { result in
        switch result.outcome {
        case .saved:
          Text(L10n.text("people.import-file-saved", result.name))
            .accessibilityIdentifier("people-import-saved")
          if let note = result.note {
            Text(note).font(AppStyle.caption).foregroundStyle(.secondary)
              .accessibilityIdentifier("people-import-note")
          }
        case .refused(let message):
          Text("\(result.name): \(message)").foregroundStyle(.red)
            .accessibilityIdentifier("people-import-refused")
        }
      }
    case .failed(let message):
      Text(message).foregroundStyle(.red).accessibilityIdentifier("people-import-failed")
    }
  }
}

enum SampleFilePicker {
  @MainActor static func pick(environment: [String: String] = ProcessInfo.processInfo.environment)
    -> [URL]
  {
    if ApplicationDataLocation.override(environment: environment) != nil,
      let list = environment["DICT_SAMPLE_FILES"], !list.isEmpty
    {
      return list.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.mpeg4Audio, .wav, .mp3]
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    return panel.runModal() == .OK ? panel.urls : []
  }
}
