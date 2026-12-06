import AppKit
import DictCore
import DictStorage
import SwiftUI
import UniformTypeIdentifiers

struct PeopleView: View {
  @ObservedObject var model: PeopleModel
  @ObservedObject var sampleImport: VoiceSampleImportModel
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
      Text(L10n.text("people.privacy-note")).font(AppStyle.caption).foregroundStyle(.secondary)
      if let failure = model.failure {
        Text(failure).font(AppStyle.caption).foregroundStyle(.red)
          .accessibilityIdentifier("people-error")
      }
    }
    .task { await model.reload() }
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

  private var conflicts: Int? {
    model.mergePreview.flatMap {
      $0.source == source.id && $0.target == target ? $0.conflicts : nil
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.m) {
      Text(L10n.text("people.merge-title", source.name)).font(DesignTokens.Typography.section)
      Text(L10n.text("people.merge-explain")).font(AppStyle.caption).foregroundStyle(.secondary)
      Picker(L10n.text("people.merge-target"), selection: $target) {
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
          guard let target else { return }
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
    .task(id: target) {
      guard let target else { return }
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
          .disabled(!agreed || model.files.isEmpty)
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

  @ViewBuilder private var content: some View {
    switch model.phase {
    case .idle:
      EmptyView()
    case .choosing:
      Text(L10n.text("people.import-prompt")).font(AppStyle.caption).foregroundStyle(.secondary)
      Button(L10n.text("people.import-choose")) { model.choose(SampleFilePicker.pick()) }
        .accessibilityIdentifier("people-import-choose")
      ForEach(model.files, id: \.self) { Text($0.lastPathComponent).font(AppStyle.caption) }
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
