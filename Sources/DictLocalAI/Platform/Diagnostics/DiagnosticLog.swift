import Darwin
import DictCore
import Foundation
import OSLog

final class DiagnosticLog: @unchecked Sendable {
  static let shared = DiagnosticLog()

  private let lock = NSLock()
  private let writer: BoundedSessionLog?
  private(set) var activeLogURL: URL?
  private let system = Logger(subsystem: "app.dictlocalai", category: "diagnostics")
  private let started = ProcessInfo.processInfo.systemUptime
  private let heartbeatLock = NSLock()
  private var heartbeat = WatchdogHeartbeat(now: ProcessInfo.processInfo.systemUptime)
  private var watchdog: DispatchSourceTimer?
  private var dropped = DroppedLogRun()

  private init() {
    let fileManager = FileManager.default
    let base = DiagnosticLogDirectory.activeDirectory()
    try? fileManager.createDirectory(
      at: base, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let name =
      "session-\(formatter.string(from: Date()))-\(ProcessInfo.processInfo.processIdentifier).log"
    let url = base.appendingPathComponent(name)
    if (try? base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false {
      writer = try? BoundedSessionLog(url: url)
    } else {
      writer = nil
    }
    activeLogURL = writer == nil ? nil : url
    DispatchQueue.global(qos: .utility).async {
      Self.pruneClosedLogs(in: base, active: url)
    }
  }

  private static func pruneClosedLogs(in base: URL, active: URL) {
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
    ]
    guard (try? base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
      let children = try? FileManager.default.contentsOfDirectory(
        at: base, includingPropertiesForKeys: Array(keys))
    else { return }
    let entries: [DiagnosticRetentionPolicy.Entry] = children.compactMap { url in
      guard url != active,
        let pid = DiagnosticRetentionPolicy.sessionPID(url.lastPathComponent),
        kill(pid, 0) == -1, errno == ESRCH,
        let values = try? url.resourceValues(forKeys: keys),
        values.isRegularFile == true, values.isSymbolicLink == false,
        let size = values.fileSize, let modified = values.contentModificationDate
      else { return nil }
      return .init(name: url.lastPathComponent, bytes: Int64(size), modified: modified)
    }
    for name in DiagnosticRetentionPolicy.removals(entries, now: Date()) {
      let url = base.appendingPathComponent(name)
      guard url != active,
        let pid = DiagnosticRetentionPolicy.sessionPID(name),
        kill(pid, 0) == -1, errno == ESRCH,
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
        values.isRegularFile == true, values.isSymbolicLink == false
      else { continue }
      try? FileManager.default.removeItem(at: url)
    }
  }

  func event(_ area: String, _ name: String, _ values: String = "") {
    let line = format(area, name, values)
    lock.lock()
    if let writer {
      do {
        if dropped.pending > 0 {
          try writer.append(
            Data(
              format("diagnostics", "lines_dropped", "count=\(dropped.pending)").utf8))
          dropped.clear()
        }
        try writer.append(Data(line.utf8))
      } catch {
        if dropped.failed() { reportFirstDroppedWrite(error) }
      }
    }
    lock.unlock()
    if area == "usage" {
      system.info("\(line, privacy: .private)")
    } else {
      system.debug("\(line, privacy: .private)")
    }
  }

  private func format(_ area: String, _ name: String, _ values: String) -> String {
    let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started)
    return "[+\(elapsed)s] [\(area)] \(name) \(DiagnosticSanitizer.scrub(values))\n"
  }

  // Send the write failure to the system log when the file cannot accept the entry.
  private func reportFirstDroppedWrite(_ error: Error) {
    let ns = error as NSError
    system.error(
      "session log write failed domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)"
    )
  }

  func mainHeartbeat() {
    heartbeatLock.withLock { heartbeat.beat(now: ProcessInfo.processInfo.systemUptime) }
  }

  func suspendWatchdog(_ suspended: Bool) {
    heartbeatLock.withLock {
      heartbeat.setSuspended(suspended, now: ProcessInfo.processInfo.systemUptime)
    }
  }

  func startWatchdog() {
    heartbeatLock.withLock {
      guard watchdog == nil else { return }
      heartbeat = WatchdogHeartbeat(now: ProcessInfo.processInfo.systemUptime)
      let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
      watchdog = timer
      timer.schedule(deadline: .now() + 5, repeating: 5)
      timer.setEventHandler { [weak self] in
        guard let self else { return }
        let lag = self.heartbeatLock.withLock {
          self.heartbeat.poll(now: ProcessInfo.processInfo.systemUptime)
        }
        if let lag { self.event("watchdog", "main_thread_stall", "seconds=\(Int(lag))") }
      }
      timer.resume()
    }
  }

  func stopWatchdog() {
    heartbeatLock.withLock {
      watchdog?.cancel()
      watchdog = nil
      heartbeat.setSuspended(true, now: ProcessInfo.processInfo.systemUptime)
    }
  }
}

/// Track dropped lines until the next successful write can report them.
struct DroppedLogRun {
  private(set) var pending = 0

  /// Counts a lost line. True for the first loss of a run, which is the one to report.
  mutating func failed() -> Bool {
    pending += 1
    return pending == 1
  }

  mutating func clear() { pending = 0 }
}
