import DictApplication
import DictCore
import Foundation
import Synchronization

final class RecordBox: Sendable {
  let id = Mutex<UUID?>(nil)
}

final class DictationRecording: Sendable {
  private final class ReplaySource: Sendable {
    private let reader: Mutex<SequentialAudioReader>

    init(_ reader: sending SequentialAudioReader) {
      self.reader = Mutex(reader)
    }

    func read(_ count: Int, session: RecognitionSession) throws -> [Float] {
      try reader.withLock { try $0.read(count, session: session) }
    }
  }

  nonisolated static func temporaryDirectory(in root: URL = Paths.data) -> URL {
    root.appendingPathComponent("Dictation Temp", isDirectory: true)
  }

  static let queueLimitFrames = AudioWindow.sampleRate * 30

  nonisolated static func prepareTemporaryDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.path)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var target = directory
    try target.setResourceValues(values)
  }

  @discardableResult
  nonisolated static func removeTemporaryLeftovers(in root: URL = Paths.data) -> Int {
    let directory = temporaryDirectory(in: root)
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return 0 }
    var removed = 0
    for file in files where (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
    if removed > 0 {
      DiagnosticLog.shared.event("dictation", "temp_audio_removed", "files=\(removed)")
    }
    return removed
  }

  private let file: HistoryAudioFile
  private let url: URL
  var queuedFrameCount: Int { file.queuedFrameCount }
  private let temporary: Bool
  private let boundRecord = RecordBox()
  private struct State {
    var offered = 0
    var closing: Task<Bool, Never>?
  }
  private let state = Mutex(State())

  init?(
    keepsAudio: Bool, link: (@Sendable (String, UUID) throws -> Void)?,
    unlink: (@Sendable (UUID) throws -> Void)? = nil,
    historyDirectory: URL = HistoryAudioFile.directory(in: Paths.data),
    temporaryDirectory: URL = DictationRecording.temporaryDirectory(),
    queueLimitFrames: Int = DictationRecording.queueLimitFrames,
    freeBytes: @escaping @Sendable (URL) -> Int64? = HistoryAudioFile.measuredFreeBytes,
    makeOutput: @escaping @Sendable (URL, HistoryAudioFile.Kind) throws -> any HistoryAudioOutput =
      HistoryAudioFile.defaultOutput
  ) {
    let record = boundRecord
    do {
      if keepsAudio {
        file = try HistoryAudioFile(
          kind: .dictation, directory: historyDirectory,
          onStored: { name in
            guard let id = record.id.withLock({ $0 }), let link else { return }
            try link(name, id)
          },
          onUnlinked: { _ in
            guard let id = record.id.withLock({ $0 }), let unlink else { return }
            try unlink(id)
          },
          maxQueuedFrames: queueLimitFrames, freeBytes: freeBytes, makeOutput: makeOutput)
        url = historyDirectory.appendingPathComponent(file.name)
      } else {
        try Self.prepareTemporaryDirectory(temporaryDirectory)
        file = try HistoryAudioFile(
          kind: .dictation, directory: temporaryDirectory,
          maxQueuedFrames: queueLimitFrames, fileMode: 0o600, freeBytes: freeBytes,
          makeOutput: makeOutput)
        url = temporaryDirectory.appendingPathComponent(file.name)
      }
    } catch {
      DiagnosticLog.shared.event(
        "dictation", "audio_file_unavailable",
        "temporary=\(!keepsAudio) error_type=\(type(of: error))\(error is HistoryAudioFile.LowSpaceError ? " reason=low_space" : "")"
      )
      return nil
    }
    temporary = !keepsAudio
    DiagnosticLog.shared.event(
      "dictation", "audio_file_opened", "temporary=\(temporary)")
  }

  var pendingName: String? { temporary ? nil : file.name }
  var sampleCount: Int { Int(file.health.writtenFrames) }
  var truncated: Bool { file.health.truncated }
  var backlogged: Bool { file.health.stop == .backlog }

  func bind(record id: UUID?) { boundRecord.id.withLock { $0 = id } }

  @discardableResult
  func write(_ samples: [Float]) -> Bool {
    guard !samples.isEmpty else { return true }
    return state.withLock { state in
      guard file.write(samples, at: Double(state.offered) / Double(AudioWindow.sampleRate)) else {
        return false
      }
      state.offered += samples.count
      return true
    }
  }

  func waitForWrites() { file.waitForWrites() }

  @discardableResult
  func close() -> Task<Bool, Never> {
    let file = file
    return state.withLock { state in
      if let closing = state.closing { return closing }
      let task = Task.detached(priority: .utility) { file.finalizeSynchronously() }
      state.closing = task
      return task
    }
  }

  func reader() async -> sending SequentialAudioReader? {
    guard await close().value else { return nil }
    return try? SequentialAudioReader(url: url)
  }

  var fileURL: URL { url }

  @MainActor
  func replay(
    session: RecognitionSession, piece: Int = 64_000,
    _ sink: ([Float], Int) async -> Void
  ) async throws -> Int {
    guard let reader = await reader() else {
      throw AppFailure("audio.could-not-decode-the-audio")
    }
    let source = ReplaySource(reader)
    var fed = 0
    while !session.cancelled {
      let samples = try await Task.detached(priority: .userInitiated) { @Sendable in
        try source.read(piece, session: session)
      }.value
      if samples.isEmpty { break }
      await sink(samples, fed)
      fed += samples.count
    }
    return fed
  }

  func discard(unlinking: Bool = false) {
    file.discard(unlinking: unlinking)
    DiagnosticLog.shared.event("dictation", "audio_file_discarded", "temporary=\(temporary)")
  }

  func succeeded(saveHistory: Bool, keepsAudio: Bool) {
    if temporary || !saveHistory || !keepsAudio {
      discard(unlinking: saveHistory && !temporary)
    } else {
      close()
    }
  }
}
