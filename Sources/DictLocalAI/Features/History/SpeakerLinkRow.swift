import SwiftUI

struct SpeakerLinkRow: View {
  @ObservedObject var model: SpeakerLinksModel
  let slot: String
  let context: SpeakerLinkContext?
  let typedName: String
  @ObservedObject var samples: HistoryVoiceSampleModel
  let sampleSource: SpeakerSampleSource
  @State private var newName = ""
  @State private var choice: PersonSelection?
  @State private var agreed = false

  static func suggestionTexts(
    for name: String, format: (String, [CVarArg]) -> String = L10n.format
  ) -> (candidate: String, accept: String, reject: String) {
    (
      format("speaker-link.suggested", [name]), format("speaker-link.accept", [name]),
      format("speaker-link.not-this", [name])
    )
  }

  struct PersonSelection {
    let context: SpeakerLinkContext?
    let offered: UUID
    let chosen: UUID?

    func value(context: SpeakerLinkContext?, offered: UUID, enabled: [UUID]) -> UUID? {
      let requested = self.context == context && self.offered == offered ? chosen : offered
      return requested.flatMap { enabled.contains($0) ? $0 : nil }
    }
  }

  private var link: SpeakerSlotLink { model.link(for: slot, on: context) }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
      HStack(spacing: DesignTokens.Spacing.xs) {
        Menu(L10n.text("speaker-link.link")) { menuItems }
          .font(AppStyle.caption)
          .disabled(model.busy || context == nil || context != model.shownContext)
          .accessibilityIdentifier("speaker-link-menu-\(slot)")
        if let state = stateText {
          Text(state).font(AppStyle.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("speaker-link-state-\(slot)")
        }
      }
      if let suggested = link.suggested, let runID = link.suggestedRunID, link.assigned == nil,
        context != nil
      {
        let texts = Self.suggestionTexts(for: suggested.name)
        Text(texts.candidate)
          .font(AppStyle.caption).foregroundStyle(.secondary)
          .accessibilityIdentifier("speaker-link-candidate-\(slot)")
        HStack(spacing: DesignTokens.Spacing.xs) {
          Button(L10n.text("speaker-link.accept-short")) {
            act {
              await model.acceptSuggestion(
                slot: slot, person: suggested.id, runID: runID, on: $0)
            }
          }
          .accessibilityLabel(texts.accept)
          .accessibilityIdentifier("speaker-link-accept-\(slot)")
          Button(L10n.text("speaker-link.reject-short")) {
            act {
              await model.rejectSuggestion(
                slot: slot, person: suggested.id, runID: runID, on: $0)
            }
          }
          .accessibilityLabel(texts.reject)
          .accessibilityIdentifier("speaker-link-reject-\(slot)")
        }
        .font(AppStyle.caption)
        .disabled(model.busy)
      }
      if let applied = link.applied, let runID = link.appliedRunID, link.assigned == nil,
        context != nil
      {
        Button(L10n.text("speaker-link.not-this", applied.name)) {
          act {
            await model.rejectSuggestion(slot: slot, person: applied.id, runID: runID, on: $0)
          }
        }
        .font(AppStyle.caption)
        .disabled(model.busy)
        .accessibilityIdentifier("speaker-link-reject-applied-\(slot)")
      }
      if link.needsConfirmation {
        let shown = link.pendingKeys
        let names = link.pendingNames
        Button(L10n.text("speaker-link.confirm")) {
          if let context {
            Task {
              await model.confirmStale(slot: slot, expecting: shown, names: names, on: context)
            }
          }
        }
        .font(AppStyle.caption)
        .disabled(model.busy)
        .accessibilityIdentifier("speaker-link-confirm-\(slot)")
      }
      if model.preselected?.slot == slot {
        chosenPersonFields
      } else if model.creatingSlot == slot {
        newPersonFields
      }
      if let person = link.assigned, let context { sampleBlock(person, context) }
      if let failure = model.failure {
        Text(failure).font(AppStyle.caption).foregroundStyle(.red)
          .accessibilityIdentifier("speaker-link-error")
      }
    }
  }

  private var stateText: String? {
    if link.needsConfirmation {
      let names = link.pendingPeople.map { pending -> String in
        guard let person = pending.person else { return L10n.text("speaker-link.deleted-person") }
        return pending.rejected ? L10n.text("speaker-link.not-this", person.name) : person.name
      }
      return names.isEmpty
        ? L10n.text("speaker-link.waiting")
        : L10n.text("speaker-link.waiting-names", names.joined(separator: ", "))
    }
    if let person = link.assigned { return L10n.text("speaker-link.linked", person.name) }
    if let person = link.applied { return L10n.text("speaker-link.linked", person.name) }
    return nil
  }

  @ViewBuilder private var menuItems: some View {
    if let suggested = link.suggested, let runID = link.suggestedRunID {
      Button(L10n.text("speaker-link.accept", suggested.name)) {
        act { await model.acceptSuggestion(slot: slot, person: suggested.id, runID: runID, on: $0) }
      }
    }
    ForEach(model.people.filter(\.enabled)) { person in
      Button((link.assigned?.id == person.id ? "✓ " : "") + person.name) {
        act { await model.assign(slot: slot, person: person.id, on: $0) }
      }
    }
    Button(L10n.text("speaker-link.new-person")) {
      newName = typedName
      model.beginCreation(slot: slot)
    }
    if let current = link.assigned ?? link.applied {
      Divider()
      Button(L10n.text("speaker-link.not-this", current.name)) {
        if link.assigned == nil, let runID = link.appliedRunID {
          act { await model.rejectSuggestion(slot: slot, person: current.id, runID: runID, on: $0) }
        } else {
          act { await model.reject(slot: slot, person: current.id, on: $0) }
        }
      }
    } else if let current = link.suggested, let runID = link.suggestedRunID {
      Divider()
      Button(L10n.text("speaker-link.not-this", current.name)) {
        act { await model.rejectSuggestion(slot: slot, person: current.id, runID: runID, on: $0) }
      }
    }
    if hasAnyLink {
      Button(L10n.text("speaker-link.remove")) { act { await model.reset(slot: slot, on: $0) } }
    }
  }

  private var hasAnyLink: Bool {
    link.assigned != nil || link.applied != nil || link.suggested != nil || !link.rejected.isEmpty
      || link.needsConfirmation
  }

  private var newPersonFields: some View {
    HStack(spacing: DesignTokens.Spacing.xs) {
      TextField(L10n.text("speaker-link.new-person-placeholder"), text: $newName)
        .onSubmit(create)
        .accessibilityIdentifier("speaker-link-new-name-\(slot)")
      Button(L10n.text("speaker-link.create"), action: create)
        .disabled(model.busy || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityIdentifier("speaker-link-create-\(slot)")
      Button(L10n.text("people.cancel")) { model.cancelCreation() }
    }
    .font(AppStyle.caption)
  }

  private var chosenPersonFields: some View {
    let people = model.people.filter(\.enabled)
    let selection = Binding<UUID?>(
      get: {
        guard let offered = model.preselected?.person.id else { return nil }
        let current = choice ?? PersonSelection(context: context, offered: offered, chosen: offered)
        return current.value(context: context, offered: offered, enabled: people.map(\.id))
      },
      set: { selected in
        guard let offered = model.preselected?.person.id else { return }
        choice = PersonSelection(context: context, offered: offered, chosen: selected)
      })
    return HStack(spacing: DesignTokens.Spacing.xs) {
      Picker("", selection: selection) {
        Text(L10n.text("people.select-profile")).tag(nil as UUID?).disabled(true)
        ForEach(people) { person in
          Text(person.name).tag(Optional(person.id))
        }
      }
      .labelsHidden()
      .accessibilityIdentifier("speaker-link-chosen-\(slot)")
      Button(L10n.text("speaker-link.link-chosen")) {
        if let person = selection.wrappedValue {
          act { await model.assign(slot: slot, person: person, on: $0) }
        }
      }
      .disabled(model.busy || selection.wrappedValue == nil)
      .accessibilityIdentifier("speaker-link-link-\(slot)")
    }
    .font(AppStyle.caption)
  }

  private func sampleBlock(_ person: PersonChoice, _ context: SpeakerLinkContext) -> some View {
    let target = HistoryVoiceSampleModel.Target(
      recording: context.recording, slot: slot, person: person.id)
    let shown = samples.phase.target == target ? samples.phase : .idle
    let available =
      HistoryVoiceSample.track(of: slot, segments: sampleSource.segments, in: sampleSource.audio)
      != nil
    return VStack(alignment: .leading, spacing: DesignTokens.Spacing.xxs) {
      switch shown {
      case .idle:
        Button(L10n.text("speaker-link.add-sample")) {
          agreed = false
          samples.begin(target, isSelf: person.isSelf, segments: sampleSource.segments)
        }
        .font(AppStyle.caption)
        .disabled(!available || samples.isChecking || model.busy)
        .accessibilityIdentifier("speaker-link-sample-\(slot)")
        if !available {
          Text(L10n.text("speaker-link.sample-no-audio")).font(AppStyle.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("speaker-link-sample-unavailable-\(slot)")
        }
      case .confirming:
        Text(
          L10n.text(person.isSelf ? "people.enroll-consent-self" : "people.enroll-consent-other")
        )
        .font(AppStyle.caption)
        Toggle(L10n.text("people.enroll-agree"), isOn: $agreed)
          .font(AppStyle.caption)
          .accessibilityIdentifier("speaker-link-sample-agree-\(slot)")
        HStack(spacing: DesignTokens.Spacing.xs) {
          Button(L10n.text("people.import-check")) {
            let consented = agreed
            Task {
              await samples.add(
                to: person, target: target, segments: sampleSource.segments,
                audio: sampleSource.audio,
                consented: consented)
            }
          }
          .disabled(!agreed)
          .accessibilityIdentifier("speaker-link-sample-start-\(slot)")
          Button(L10n.text("people.cancel")) { samples.close() }
            .accessibilityIdentifier("speaker-link-sample-cancel-\(slot)")
        }
        .font(AppStyle.caption)
      case .checking:
        ProgressView(L10n.text("people.enroll-checking")).font(AppStyle.caption)
          .accessibilityIdentifier("speaker-link-sample-checking-\(slot)")
      case .saved(_, let note):
        Text(L10n.text("speaker-link.sample-saved")).font(AppStyle.caption)
          .accessibilityIdentifier("speaker-link-sample-saved-\(slot)")
        if let note { Text(note).font(AppStyle.caption).foregroundStyle(.secondary) }
        closeSampleButton
      case .refused(_, let message):
        Text(message).font(AppStyle.caption).foregroundStyle(.red)
          .accessibilityIdentifier("speaker-link-sample-refused-\(slot)")
        closeSampleButton
      case .failed(_, let message):
        Text(message).font(AppStyle.caption).foregroundStyle(.red)
          .accessibilityIdentifier("speaker-link-sample-failed-\(slot)")
        closeSampleButton
      }
    }
  }

  private var closeSampleButton: some View {
    Button(L10n.text("people.import-close")) { samples.close() }
      .font(AppStyle.caption)
      .accessibilityIdentifier("speaker-link-sample-close-\(slot)")
  }

  private func create() {
    let name = newName
    guard let context else { return }
    Task { _ = await model.createAndAssign(name: name, slot: slot, on: context) }
  }

  private func act(_ work: @escaping (SpeakerLinkContext) async -> Bool) {
    guard let context else { return }
    Task { _ = await work(context) }
  }
}
