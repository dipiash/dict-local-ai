import DictCore

extension SpeechSegmenterSettings {
  static let fileGate = SpeechSegmenterSettings(
    threshold: 0.2, exitThreshold: 0.1, minSpeechMs: 60, minSilenceMs: 100, padMs: 450)
}
