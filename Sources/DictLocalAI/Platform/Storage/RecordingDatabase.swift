import DictStorage
import Foundation

enum RecordingDatabase {
  static let shared: Result<RecordingStore, Error> = Result {
    do {
      try Paths.prepare()
      return try RecordingStore(
        url: Paths.data.appendingPathComponent("recordings.sqlite3"),
        audioDirectory: HistoryAudioFile.directory(in: Paths.data),
        onEvent: { event, details in
          DiagnosticLog.shared.event("history-db", event, details)
        },
        activeAudio: { HistoryAudioFile.active })
    } catch {
      DiagnosticLog.shared.event(
        "history-db", "initialization_failed", "error_type=\(type(of: error))")
      throw error
    }
  }

  static func recoverPendingAudio() {
    do {
      let directory = HistoryAudioFile.directory(in: Paths.data)
      try require().recoverPendingAudio { name in
        HistoryAudioFile.isDecodable(directory.appendingPathComponent(name))
      }
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: .recordingStoreDidChange, object: nil)
      }
    } catch {
      DiagnosticLog.shared.event(
        "history-db", "audio_recovery_failed", DiagnosticFields.error(error))
    }
  }

  static func require() throws -> RecordingStore { try shared.get() }
}
