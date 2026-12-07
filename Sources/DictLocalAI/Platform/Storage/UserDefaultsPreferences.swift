import Foundation

@MainActor
protocol PreferencesStorage: AnyObject {
  var enabled: Bool { get set }
  var saveHistory: Bool { get set }
  var saveAudio: Bool { get set }
  var restoreClipboard: Bool { get set }
  var nameSpeakersAutomatically: Bool { get set }
  var recordOwnVoice: Bool { get set }
  var showLivePreview: Bool { get set }
  var hooksEnabled: Bool { get set }
  var mcpEnabled: Bool { get set }
  var microphone: String { get set }
  var hold: Shortcut { get set }
  var toggle: Shortcut { get set }
}

enum PreferenceDefaults {
  static let showLivePreview = true
  static let hooksEnabled = false
  static let mcpEnabled = false
}

@MainActor
final class UserDefaultsPreferences: PreferencesStorage {
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    defaults.register(defaults: [
      "enabled": true, "history": true, "historyAudio": true, "restoreClipboard": true,
      "showLivePreview": PreferenceDefaults.showLivePreview,
      "hooksEnabled": PreferenceDefaults.hooksEnabled, "mcpEnabled": PreferenceDefaults.mcpEnabled,
      "recordOwnVoice": true,
    ])
  }

  var enabled: Bool {
    get { defaults.bool(forKey: "enabled") }
    set { defaults.set(newValue, forKey: "enabled") }
  }

  var saveHistory: Bool {
    get { defaults.bool(forKey: "history") }
    set { defaults.set(newValue, forKey: "history") }
  }

  var saveAudio: Bool {
    get { defaults.bool(forKey: "historyAudio") }
    set { defaults.set(newValue, forKey: "historyAudio") }
  }

  var restoreClipboard: Bool {
    get { defaults.bool(forKey: "restoreClipboard") }
    set { defaults.set(newValue, forKey: "restoreClipboard") }
  }

  var nameSpeakersAutomatically: Bool {
    get { defaults.bool(forKey: "nameSpeakersAutomatically") }
    set { defaults.set(newValue, forKey: "nameSpeakersAutomatically") }
  }

  var recordOwnVoice: Bool {
    get { defaults.bool(forKey: "recordOwnVoice") }
    set { defaults.set(newValue, forKey: "recordOwnVoice") }
  }

  var showLivePreview: Bool {
    get { defaults.bool(forKey: "showLivePreview") }
    set { defaults.set(newValue, forKey: "showLivePreview") }
  }

  var hooksEnabled: Bool {
    get { defaults.bool(forKey: "hooksEnabled") }
    set { defaults.set(newValue, forKey: "hooksEnabled") }
  }

  var mcpEnabled: Bool {
    get { defaults.bool(forKey: "mcpEnabled") }
    set { defaults.set(newValue, forKey: "mcpEnabled") }
  }

  var microphone: String {
    get { defaults.string(forKey: "microphone") ?? "" }
    set { defaults.set(newValue, forKey: "microphone") }
  }

  var hold: Shortcut {
    get { shortcut("hold") ?? .hold }
    set { store(newValue, key: "hold") }
  }

  var toggle: Shortcut {
    get { shortcut("toggle") ?? .toggle }
    set { store(newValue, key: "toggle") }
  }

  private func shortcut(_ key: String) -> Shortcut? {
    defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
  }

  private func store(_ shortcut: Shortcut, key: String) {
    if let data = try? JSONEncoder().encode(shortcut) { defaults.set(data, forKey: key) }
  }
}
