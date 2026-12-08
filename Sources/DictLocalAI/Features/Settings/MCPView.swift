import AppKit
import SwiftUI

enum MCPClientConfig {
  static func json(executable: String) -> String {
    let object: [String: Any] = [
      "mcpServers": ["dict-local-ai": ["command": executable, "args": ["--mcp"]]]
    ]
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
      let text = String(data: data, encoding: .utf8)
    else { return "" }
    return text
  }

  static var current: String { json(executable: Bundle.main.executablePath ?? "") }
}

struct MCPView: View {
  @ObservedObject var preferences: Preferences
  @State private var copied = false

  var body: some View {
    SettingsFormPage(
      title: L10n.text("settings.mcp"), subtitle: L10n.text("settings.mcp-subtitle")
    ) {
      SettingsSection(L10n.text("settings.mcp")) {
        SettingsToggleRow(
          title: L10n.text("settings.mcp-enable"), isOn: $preferences.mcpEnabled
        )
        .accessibilityIdentifier("settings-mcp-enabled")
        Text(L10n.text("settings.mcp-hint"))
          .font(AppStyle.caption).foregroundStyle(.secondary)
      }
      SettingsSection(L10n.text("settings.mcp-config")) {
        Text(L10n.text("settings.mcp-config-hint"))
          .font(AppStyle.caption).foregroundStyle(.secondary)
        Text(MCPClientConfig.current)
          .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
          .accessibilityIdentifier("settings-mcp-config")
        Button(L10n.text(copied ? "settings.mcp-copied" : "settings.mcp-copy")) {
          UsageTelemetry.action(.settings, .copyMCPConfig)
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(MCPClientConfig.current, forType: .string)
          copied = true
        }
        .accessibilityIdentifier("settings-mcp-copy")
      }
    }
  }
}
