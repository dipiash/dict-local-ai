import AVFoundation
import DictApplication
import DictCore
import Foundation
import Synchronization

final class HistoryAudioFile: @unchecked Sendable {
  private static let rate = Double(AudioWindow.sampleRate)
  private static let chunk = AudioWindow.sampleRate * 60

  static func directory(in root: URL) -> URL {
    root.appendingPathComponent("Audio", isDirectory: true)
  }

  enum Kind: String { case dictation, meeting, file }

  private struct Live {
    var files: [String: HistoryAudioFile] = [:]
    var admissionClosed = false
  }
  private static let liveFiles = Mutex(Live())
  static var active: Set<String> { liveFiles.withLock { Set($0.files.keys) } }
  struct AdmissionClosedError: Error {}

  static func reopenAdmission() { liveFiles.withLock { $0.admissionClosed = false } }

  let name: String
  let kind: Kind
  private let url: URL
  private let queue = DispatchQueue(label: "dict.recording.audio", qos: .utility)
  private var output: (any HistoryAudioOutput)?
  private var finishError: Error?
  private var unfinalized: (@Sendable () -> Void)?
  private var writerFailed = false
  private var storedFrames: Int64 = 0
  private var discarded = false
  enum StopReason: String, Sendable {
    case lowSpace = "low_space"
    case writeFailed = "write_failed"
    case backlog
  }
  struct Health: Sendable {
    var writtenFrames: Int64 = 0
    var stop: StopReason?
    var truncated: Bool { stop != nil }
  }
  private let healthState = Mutex(Health())
  var health: Health { healthState.withLock { $0 } }
  private let queuedFrames = Mutex(0)
  private let maxQueuedFrames: Int?
  private var linked = false
  private var timeline = MeetingTimeline()
  private let finalizationReserve: Int64
  private let freeBytes: @Sendable (URL) -> Int64?
  static let defaultFinalizationReserve: Int64 = 1_048_576
  private static let portionFrames = AudioWindow.sampleRate * 5
  private static func bytes(frames: Int) -> Int64 { Int64(frames) * 2 }

  struct LowSpaceError: Error {}

  static let defaultOutput: @Sendable (URL, Kind) throws -> any HistoryAudioOutput = {
    try AssetWriterAudioOutput(
      url: $0, realTime: $1 != .file,
      fragmentSeconds: $1 == .dictation
        ? AssetWriterAudioOutput.dictationFragmentSeconds : AssetWriterAudioOutput.fragmentSeconds)
  }

  private var onStored: (@Sendable (String) throws -> Void)?
  private let onOpened: (@Sendable (String) throws -> Void)?
  private let afterRelease: (@Sendable (URL) -> Void)?
  private let makeOutput: @Sendable (URL, Kind) throws -> any HistoryAudioOutput
  private let onUnlinked: (@Sendable (String) throws -> Void)?
  private let stopLock = NSLock()
  private var importCancellationRequested = false

  init(
    kind: Kind, directory: URL = HistoryAudioFile.directory(in: Paths.data),
    finalizationReserve: Int64 = HistoryAudioFile.defaultFinalizationReserve,
    onStored: (@Sendable (String) throws -> Void)? = nil,
    onOpened: (@Sendable (String) throws -> Void)? = nil,
    afterRelease: (@Sendable (URL) -> Void)? = nil,
    onUnlinked: (@Sendable (String) throws -> Void)? = nil,
    maxQueuedFrames: Int? = nil, fileMode: Int? = nil,
    freeBytes: @escaping @Sendable (URL) -> Int64? = HistoryAudioFile.measuredFreeBytes,
    makeOutput: @escaping @Sendable (URL, Kind) throws -> any HistoryAudioOutput =
      HistoryAudioFile.defaultOutput
  ) throws {
    self.kind = kind
    self.onUnlinked = onUnlinked
    self.maxQueuedFrames = maxQueuedFrames
    self.freeBytes = freeBytes
    self.onStored = onStored
    self.onOpened = onOpened
    self.afterRelease = afterRelease
    self.makeOutput = makeOutput
    self.finalizationReserve = finalizationReserve
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    if let free = freeBytes(directory),
      free < finalizationReserve + Self.bytes(frames: Self.portionFrames)
    {
      throw LowSpaceError()
    }
    let fileName = UUID().uuidString.lowercased() + ".m4a"
    name = fileName
    url = directory.appendingPathComponent(fileName)
    let admitted = Self.liveFiles.withLock { live -> Bool in
      guard !live.admissionClosed else { return false }
      live.files[fileName] = self
      return true
    }
    guard admitted else { throw AdmissionClosedError() }
    do {
      let created = try makeOutput(url, kind)
      output = created
      if let fileMode {
        do {
          try FileManager.default.setAttributes(
            [.posixPermissions: fileMode], ofItemAtPath: url.path)
        } catch {
          created.cancel()
          output = nil
          throw error
        }
      }
    } catch {
      Self.liveFiles.withLock { _ = $0.files.removeValue(forKey: fileName) }
      try? FileManager.default.removeItem(at: url)
      throw error
    }
    if let onOpened {
      queue.async { [self] in
        for attempt in 1...3 {
          do { return try onOpened(fileName) } catch {
            DiagnosticLog.shared.event(
              "history-audio", "pending_name_failed",
              "\(logID) attempt=\(attempt) \(DiagnosticFields.error(error))")
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.3) }
          }
        }
      }
    }
  }

  var acceptedFrames: Int64 { queue.sync { storedFrames } }

  @discardableResult
  func write(_ samples: [Float], at seconds: Double) -> Bool {
    if let maxQueuedFrames {
      let accepted = queuedFrames.withLock { queued in
        guard healthState.withLock({ $0.stop != .backlog }),
          queued + samples.count <= maxQueuedFrames
        else { return false }
        queued += samples.count
        return true
      }
      guard accepted else {
        let first = healthState.withLock { health in
          defer { health.stop = health.stop ?? .backlog }
          return health.stop != .backlog
        }
        if first {
          DiagnosticLog.shared.event(
            "history-audio", "stopped_backlog", "\(logID) limit_frames=\(maxQueuedFrames)")
        }
        return false
      }
    }
    queue.async { [self] in
      defer { if maxQueuedFrames != nil { queuedFrames.withLock { $0 -= samples.count } } }
      guard output != nil else { return }
      let place = timeline.place(count: samples.count, at: seconds)
      if place.rewound > 0 {
        DiagnosticLog.shared.event("history-audio", "clock_rewound", "samples=\(place.rewound)")
      }
      var gap = place.pad
      while gap > 0, output != nil {
        let count = min(gap, Self.chunk)
        append(ArraySlice(repeating: 0, count: count))
        gap -= count
      }
      append(samples.dropFirst(place.drop).prefix(place.keep))
    }
    return true
  }

  var queuedFrameCount: Int { queuedFrames.withLock { $0 } }

  func waitForWrites() { queue.sync {} }

  func close() {
    queue.async { [self] in _ = finalizeOutput() }
  }

  func close(linking onStored: @escaping @Sendable (String) throws -> Void) {
    queue.async { [self] in
      self.onStored = onStored
      _ = finalizeOutput()
    }
  }

  func finalizeSynchronously() -> Bool {
    queue.sync { finalizeOutput() }
  }

  private var logID: String { "kind=\(kind.rawValue) audio=\(DiagnosticFields.audioID(name))" }

  private func finalizeOutput() -> Bool {
    closeOutput()
    if let untilDone = unfinalized {
      DiagnosticLog.shared.event("history-audio", "finish_timeout", logID)
      let name = name
      DispatchQueue.global(qos: .utility).async {
        untilDone()
        Self.liveFiles.withLock { _ = $0.files.removeValue(forKey: name) }
      }
      return false
    }
    if finishError != nil {
      Self.liveFiles.withLock { _ = $0.files.removeValue(forKey: name) }
      return false
    }
    afterRelease?(url)
    let kept = !discarded && storedFrames > 0 && Self.isDecodable(url)
    if !kept && !discarded {
      if !writerFailed { try? FileManager.default.removeItem(at: url) }
      if storedFrames > 0 {
        DiagnosticLog.shared.event("history-audio", "close_failed", "\(logID) reason=unreadable")
      }
    }
    DiagnosticLog.shared.event(
      "history-audio", "closed", "\(logID) seconds=\(Int(Double(storedFrames) / Self.rate))")
    if kept, !linked { link() }
    Self.liveFiles.withLock { _ = $0.files.removeValue(forKey: name) }
    return kept
  }

  static func isDecodable(_ url: URL) -> Bool {
    guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return false }
    let step = AVAudioFrameCount(rate)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: step)
    else { return false }
    var total: Int64 = 0
    while total < file.length {
      let want = AVAudioFrameCount(min(Int64(step), file.length - total))
      do { try file.read(into: buffer, frameCount: want) } catch { return false }
      if buffer.frameLength != want { return false }
      total += Int64(want)
    }
    return true
  }

  private func closeOutput() {
    guard let output else { return }
    self.output = nil
    if storedFrames == 0 {
      output.cancel()
      return
    }
    switch output.finish() {
    case .completed: break
    case .timedOut(let untilDone): unfinalized = untilDone
    case .failed(let error):
      finishError = error
      DiagnosticLog.shared.event(
        "history-audio", "finish_failed", "\(logID) \(DiagnosticFields.error(error))")
    }
  }

  private func link() {
    linked = true
    guard let onStored else { return }
    do {
      try onStored(name)
      DispatchQueue.main.async {
        NotificationCenter.default.post(name: .recordingStoreDidChange, object: nil)
      }
    } catch {
      DiagnosticLog.shared.event(
        "history-audio", "link_failed", "\(logID) \(DiagnosticFields.error(error))")
      if (error as? RecordingStorageError)?.kind == .missingRecord {
        try? FileManager.default.removeItem(at: url)
      }
    }
  }

  func finalizeBeforeExit() {
    let began = ProcessInfo.processInfo.systemUptime
    stopLock.withLock { importCancellationRequested = true }
    queue.sync {}
    let millis = Int((ProcessInfo.processInfo.systemUptime - began) * 1_000)
    DiagnosticLog.shared.event(
      "history-audio", "quit_wait", "kind=\(kind.rawValue) ms=\(millis)")
  }

  static func finalizeAllBeforeExit(closeAdmission: Bool = false) {
    let files = liveFiles.withLock { live -> [HistoryAudioFile] in
      if closeAdmission { live.admissionClosed = true }
      return Array(live.files.values)
    }
    for file in files { file.stopLock.withLock { file.importCancellationRequested = true } }
    for file in files { file.finalizeBeforeExit() }
  }

  private var shouldStopImport: Bool { stopLock.withLock { importCancellationRequested } }

  func discard(unlinking: Bool = false) {
    queue.async { [self] in
      if unlinking, let onUnlinked {
        do { try onUnlinked(name) } catch {
          DiagnosticLog.shared.event(
            "history-audio", "unlink_failed", "\(logID) \(DiagnosticFields.error(error))")
        }
      }
      discarded = true
      output?.cancel()
      output = nil
      Self.liveFiles.withLock { _ = $0.files.removeValue(forKey: name) }
      try? FileManager.default.removeItem(at: url)
      DiagnosticLog.shared.event("history-audio", "discarded", logID)
    }
  }

  static func measuredFreeBytes(in directory: URL) -> Int64? {
    (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity).map(Int64.init)
  }

  private var budgetFrames = 0

  private func append(_ samples: ArraySlice<Float>) {
    var rest = samples
    while output != nil, !rest.isEmpty {
      if budgetFrames == 0 {
        if let free = freeBytes(url.deletingLastPathComponent()),
          free < finalizationReserve + Self.bytes(frames: Self.portionFrames)
        {
          closeOutput()
          healthState.withLock { $0.stop = $0.stop ?? .lowSpace }
          DiagnosticLog.shared.event(
            "history-audio", "stopped_low_space", "\(logID) free_mb=\(free / 1_048_576)")
          return
        }
        budgetFrames = Self.portionFrames
      }
      let portion = rest.prefix(budgetFrames)
      rest = rest.dropFirst(portion.count)
      budgetFrames -= portion.count
      write(portion: portion)
    }
  }

  private func write(portion samples: ArraySlice<Float>) {
    guard let output else { return }
    do {
      try output.append(samples, atFrame: storedFrames)
      storedFrames += Int64(samples.count)
      healthState.withLock { $0.writtenFrames = storedFrames }
    } catch {
      if case .timedOut(let untilDone) = output.finish() { unfinalized = untilDone }
      writerFailed = true
      healthState.withLock { $0.stop = $0.stop ?? .writeFailed }
      self.output = nil
      DiagnosticLog.shared.event(
        "history-audio", "write_failed", "\(logID) \(DiagnosticFields.error(error))")
    }
  }

  static func save(
    _ samples: [Float], enabled: Bool = true,
    directory: URL = HistoryAudioFile.directory(in: Paths.data),
    onStored: (@Sendable (String) throws -> Void)? = nil,
    onOpened: (@Sendable (String) throws -> Void)? = nil
  ) -> HistoryAudioFile? {
    guard !samples.isEmpty,
      let audio = make(
        kind: .dictation, enabled: enabled, directory: directory, onStored: onStored,
        onOpened: onOpened)
    else { return nil }
    audio.write(samples, at: 0)
    audio.close()
    return audio
  }

  static func copy(
    from source: URL, enabled: Bool = true, limitSeconds: Double? = nil,
    directory: URL = HistoryAudioFile.directory(in: Paths.data),
    onStored: (@Sendable (String) throws -> Void)? = nil,
    onOpened: (@Sendable (String) throws -> Void)? = nil
  ) -> HistoryAudioFile? {
    guard
      let audio = make(
        kind: .file, enabled: enabled, directory: directory, onStored: onStored,
        onOpened: onOpened)
    else { return nil }
    audio.queue.async {
      let scoped = source.startAccessingSecurityScopedResource()
      defer { if scoped { source.stopAccessingSecurityScopedResource() } }
      let reader: AudioFileReader
      do { reader = try AudioFileReader(url: source) } catch {
        audio.output?.cancel()
        audio.output = nil
        try? FileManager.default.removeItem(at: audio.url)
        DiagnosticLog.shared.event("history-audio", "copy_failed", "reason=unreadable_source")
        return
      }
      do {
        let session = RecognitionSession()
        var start = 0
        var total = reader.sampleCount
        if let limitSeconds, limitSeconds.isFinite {
          let limit = Int((max(0, limitSeconds) * rate).rounded(.up))
          if limit < total {
            total = limit
            DiagnosticLog.shared.event(
              "history-audio", "copy_stopped",
              "reason=cancel \(audio.logID) seconds=\(limit / AudioWindow.sampleRate)")
          }
        }
        while start < total {
          let end = min(total, start + chunk)
          audio.append(try reader.read(start..<end, session: session)[...])
          start = end
          if audio.output == nil {
            DiagnosticLog.shared.event(
              "history-audio", "copy_stopped",
              "reason=low_space \(audio.logID) seconds=\(start / AudioWindow.sampleRate)")
            break
          }
          if start < total, audio.shouldStopImport {
            let seconds = start / AudioWindow.sampleRate
            DiagnosticLog.shared.event(
              "history-audio", "copy_stopped", "reason=quit seconds=\(seconds)")
            break
          }
        }
      } catch {
        DiagnosticLog.shared.event("history-audio", "copy_failed", "error_type=\(type(of: error))")
      }
    }
    audio.close()
    return audio
  }

  static func make(
    kind: Kind, enabled: Bool = true, directory: URL = HistoryAudioFile.directory(in: Paths.data),
    onStored: (@Sendable (String) throws -> Void)? = nil,
    onOpened: (@Sendable (String) throws -> Void)? = nil
  ) -> HistoryAudioFile? {
    guard enabled else { return nil }
    do {
      return try HistoryAudioFile(
        kind: kind, directory: directory, onStored: onStored, onOpened: onOpened)
    } catch {
      DiagnosticLog.shared.event(
        "history-audio", "open_failed",
        "kind=\(kind.rawValue) error_type=\(type(of: error))\(error is LowSpaceError ? " reason=low_space" : "")"
      )
      return nil
    }
  }
}
