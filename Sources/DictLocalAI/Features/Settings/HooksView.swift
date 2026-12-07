import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HooksView: View {
  @ObservedObject var preferences: Preferences
  @ObservedObject var hooks: HookService
  @State private var openError: String?

  var body: some View {
    SettingsFormPage(
      title: L10n.text("settings.hooks"), subtitle: L10n.text("settings.hooks-subtitle")
    ) {
      SettingsSection(L10n.text("settings.hooks")) {
        SettingsToggleRow(
          title: L10n.text("settings.hooks-enable"), isOn: $preferences.hooksEnabled
        )
        .accessibilityIdentifier("settings-hooks-enabled")
        Text(L10n.text("settings.hooks-hint"))
          .font(AppStyle.caption).foregroundStyle(.secondary)
        Button(L10n.text("settings.hooks-open-file")) {
          UsageTelemetry.action(.settings, .openHooksFile)
          do {
            let url = try hooks.prepareFile()
            Task { await hooks.load() }
            guard let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) else {
              throw CocoaError(.fileNoSuchFile)
            }
            Task {
              do {
                _ = try await NSWorkspace.shared.open(
                  [url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
                openError = nil
              } catch { openError = L10n.text("settings.hooks-open-failed") }
            }
          } catch { openError = L10n.text("settings.hooks-open-failed") }
        }
        .accessibilityIdentifier("settings-hooks-open-file")
        if let openError { Text(openError).font(AppStyle.caption).foregroundStyle(.red) }
      }
      SettingsSection(L10n.text("settings.hooks-list")) {
        if let error = hooks.configurationError {
          Text(HooksView.message(for: error)).foregroundStyle(.red)
            .accessibilityIdentifier("settings-hooks-error")
        } else if hooks.rows.isEmpty {
          Text(L10n.text("settings.hooks-empty")).foregroundStyle(.secondary)
        }
        ForEach(hooks.rows) { row in
          VStack(alignment: .leading, spacing: 2) {
            Text(row.command).lineLimit(1).truncationMode(.middle)
            Text(HooksView.detail(for: row)).font(AppStyle.caption).foregroundStyle(.secondary)
            if let failure = row.failure {
              Text(HooksView.message(for: failure)).font(AppStyle.caption).foregroundStyle(.red)
            }
          }
        }
      }
    }
    .task { await hooks.load() }
  }

  static func detail(for row: HookService.Row) -> String {
    [
      row.event.rawValue,
      L10n.text(row.enabled ? "settings.hooks-on" : "settings.hooks-off"),
      L10n.text(row.network ? "settings.hooks-network-on" : "settings.hooks-network-off"),
    ].joined(separator: " · ")
  }

  static func message(for error: HookConfigurationError) -> String {
    switch error {
    case .unreadable: L10n.text("settings.hooks-error-unreadable")
    case .invalid: L10n.text("settings.hooks-error-invalid")
    case .relativeCommand(let index): L10n.text("settings.hooks-error-relative", index + 1)
    case .timeoutOutOfRange(let index): L10n.text("settings.hooks-error-timeout", index + 1)
    }
  }

  static func message(for failure: HookFailure) -> String {
    switch failure {
    case .commandUnavailable: L10n.text("settings.hooks-failure-command-unavailable")
    case .sandboxUnavailable: L10n.text("settings.hooks-failure-sandbox-unavailable")
    case .launchFailed: L10n.text("settings.hooks-failure-launch-failed")
    case .timeout: L10n.text("settings.hooks-failure-timeout")
    case .exitCode: L10n.text("settings.hooks-failure-exit-code")
    case .emptyOutput: L10n.text("settings.hooks-failure-empty-output")
    case .outputTooLarge: L10n.text("settings.hooks-failure-output-too-large")
    case .invalidOutput: L10n.text("settings.hooks-failure-invalid-output")
    case .memoryLimit: L10n.text("settings.hooks-failure-memory-limit")
    case .limitsFailed: L10n.text("settings.hooks-failure-limits-failed")
    case .chainTimeout: L10n.text("settings.hooks-failure-chain-timeout")
    case .cancelled: L10n.text("settings.hooks-failure-cancelled")
    }
  }
}
