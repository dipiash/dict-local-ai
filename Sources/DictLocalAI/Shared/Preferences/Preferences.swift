import Combine
import Foundation

@MainActor
final class Preferences: ObservableObject {
  @Published var enabled: Bool {
    didSet {
      storage.enabled = enabled
      if oldValue != enabled { UsageTelemetry.action(.settings, .toggleEnabled, value: enabled) }
    }
  }
  @Published var saveHistory: Bool {
    didSet {
      storage.saveHistory = saveHistory
      if oldValue != saveHistory {
        UsageTelemetry.action(.settings, .toggleHistory, value: saveHistory)
      }
    }
  }
  @Published var saveAudio: Bool {
    didSet {
      storage.saveAudio = saveAudio
      if oldValue != saveAudio {
        UsageTelemetry.action(.settings, .toggleHistoryPlayback, value: saveAudio)
      }
    }
  }
  /// Saving audio requires both History and audio retention to be enabled.
  var keepsAudio: Bool { saveHistory && saveAudio }
  @Published var restoreClipboard: Bool {
    didSet {
      storage.restoreClipboard = restoreClipboard
      if oldValue != restoreClipboard {
        UsageTelemetry.action(.settings, .toggleClipboardRestore, value: restoreClipboard)
      }
    }
  }
  @Published var nameSpeakersAutomatically: Bool {
    didSet { storage.nameSpeakersAutomatically = nameSpeakersAutomatically }
  }

  @Published var recordOwnVoice: Bool {
    didSet {
      storage.recordOwnVoice = recordOwnVoice
      if oldValue != recordOwnVoice {
        UsageTelemetry.action(.settings, .toggleOwnVoice, value: recordOwnVoice)
      }
    }
  }

  @Published var showLivePreview: Bool {
    didSet {
      storage.showLivePreview = showLivePreview
      if oldValue != showLivePreview {
        UsageTelemetry.action(.settings, .toggleLivePreview, value: showLivePreview)
      }
    }
  }

  @Published var hooksEnabled: Bool {
    didSet {
      storage.hooksEnabled = hooksEnabled
      if oldValue != hooksEnabled {
        UsageTelemetry.action(.settings, .toggleHooks, value: hooksEnabled)
      }
    }
  }

  @Published var mcpEnabled: Bool {
    didSet {
      storage.mcpEnabled = mcpEnabled
      if oldValue != mcpEnabled {
        UsageTelemetry.action(.settings, .toggleMCP, value: mcpEnabled)
      }
    }
  }

  @Published var microphone: String {
    didSet {
      storage.microphone = microphone
      if oldValue != microphone {
        UsageTelemetry.action(
          .settings, .selectMicrophone,
          choice: microphone.isEmpty ? "system" : "custom")
      }
    }
  }
  @Published var hold: Shortcut {
    didSet {
      storage.hold = hold
      if oldValue != hold { UsageTelemetry.action(.settings, .setHoldShortcut) }
    }
  }
  @Published var toggle: Shortcut {
    didSet {
      storage.toggle = toggle
      if oldValue != toggle { UsageTelemetry.action(.settings, .setToggleShortcut) }
    }
  }
  private let storage: any PreferencesStorage

  init(storage: any PreferencesStorage) {
    self.storage = storage
    enabled = storage.enabled
    saveHistory = storage.saveHistory
    saveAudio = storage.saveAudio
    restoreClipboard = storage.restoreClipboard
    microphone = storage.microphone
    hooksEnabled = storage.hooksEnabled
    mcpEnabled = storage.mcpEnabled
    showLivePreview = storage.showLivePreview
    recordOwnVoice = storage.recordOwnVoice
    nameSpeakersAutomatically = storage.nameSpeakersAutomatically
    hold = storage.hold
    toggle = storage.toggle
  }
}
