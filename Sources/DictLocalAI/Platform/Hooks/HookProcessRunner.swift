import Darwin
import Foundation

struct HookLimits: Sendable {
  var memoryBytes: UInt64 = 512 * 1_048_576
  var outputBytes = 1_048_576
  var fileBlocks = 65_536
  static let standard = HookLimits()
}

struct HookRunResult: Sendable {
  var exitCode: Int32?
  var seconds: Double
  var outputBytes: Int
  var output: String?
  var failure: HookFailure?
  var cleanupIncomplete = false
}

enum HookProcessRunner {
  static let sandboxTool = "/usr/bin/sandbox-exec"
  private static func wrapper(fileBlocks: Int, cpuSeconds: Int) -> String {
    "ulimit -c 0 && ulimit -f \(fileBlocks) && ulimit -t \(cpuSeconds) || { echo x >&3; exit 1; }; exec 3>&-; exec \"$0\" \"$@\""
  }
  private static let path = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"

  static func profile(workDirectory: String, network: Bool) -> String {
    let quoted =
      "\""
      + workDirectory.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    var lines = ["(version 1)", "(allow default)"]
    if !network { lines.append("(deny network*)") }
    lines.append("(deny file-write*)")
    lines.append(
      "(allow file-write* (subpath \(quoted)) (literal \"/dev/null\") (literal \"/dev/dtracehelper\"))"
    )
    return lines.joined(separator: "\n")
  }

  private static let readBudget = 262_144
  private static let cleanupWaitNanoseconds: UInt64 = 1_000_000_000
  private static let notStartedLate: Int32 = -1
  private static let notStartedCancelled: Int32 = -2

  static func run(
    _ hook: HookDefinition, input: Data, captureOutput: Bool, limits: HookLimits = .standard,
    deadline chainDeadline: UInt64? = nil, cancelled: @escaping @Sendable () -> Bool = { false },
    startGuard: (() -> Int32) -> Int32? = { $0() }
  ) -> HookRunResult {
    let started = DispatchTime.now().uptimeNanoseconds
    func result(
      _ failure: HookFailure?, exit: Int32? = nil, bytes: Int = 0, output: String? = nil,
      cleanupIncomplete: Bool = false
    ) -> HookRunResult {
      HookRunResult(
        exitCode: exit,
        seconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9,
        outputBytes: bytes, output: output, failure: failure, cleanupIncomplete: cleanupIncomplete)
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.isExecutableFile(atPath: hook.command),
      FileManager.default.fileExists(atPath: hook.command, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else { return result(.commandUnavailable) }
    guard FileManager.default.isExecutableFile(atPath: sandboxTool) else {
      return result(.sandboxUnavailable)
    }
    let ownDeadline = started + UInt64(hook.timeoutSeconds * 1e9)
    let chainBinds = chainDeadline.map { $0 <= ownDeadline } ?? false
    let deadline = min(ownDeadline, chainDeadline ?? ownDeadline)
    let expired: HookFailure = chainBinds ? .chainTimeout : .timeout
    guard DispatchTime.now().uptimeNanoseconds < deadline else { return result(expired) }
    guard !cancelled() else { return result(.cancelled) }
    let work = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("dict-hook-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(
        at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch { return result(.launchFailed) }
    defer { try? FileManager.default.removeItem(at: work) }
    guard let resolved = realpath(work.path, nil) else { return result(.launchFailed) }
    defer { free(resolved) }
    let workPath = String(cString: resolved)

    var inbound: [Int32] = [-1, -1]
    var outbound: [Int32] = [-1, -1]
    var limitStatus: [Int32] = [-1, -1]
    func closeAll() {
      for descriptor in inbound + outbound + limitStatus where descriptor >= 0 { close(descriptor) }
    }
    guard pipe(&inbound) == 0 else { return result(.launchFailed) }
    guard pipe(&outbound) == 0 else {
      closeAll()
      return result(.launchFailed)
    }
    guard pipe(&limitStatus) == 0 else {
      closeAll()
      return result(.launchFailed)
    }
    var writeFD = inbound[1]
    var readFD = outbound[0]
    var statusFD = limitStatus[0]
    guard fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0,
      fcntl(writeFD, F_SETFL, fcntl(writeFD, F_GETFL) | O_NONBLOCK) == 0,
      fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK) == 0,
      fcntl(statusFD, F_SETFL, fcntl(statusFD, F_GETFL) | O_NONBLOCK) == 0
    else {
      closeAll()
      return result(.launchFailed)
    }

    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else {
      closeAll()
      return result(.launchFailed)
    }
    defer { posix_spawn_file_actions_destroy(&actions) }
    var attributes: posix_spawnattr_t?
    guard posix_spawnattr_init(&attributes) == 0 else {
      closeAll()
      return result(.launchFailed)
    }
    defer { posix_spawnattr_destroy(&attributes) }
    let configured = [
      posix_spawn_file_actions_adddup2(&actions, inbound[0], 0),
      posix_spawn_file_actions_adddup2(&actions, outbound[1], 1),
      posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0),
      posix_spawn_file_actions_adddup2(&actions, limitStatus[1], 3),
      posix_spawn_file_actions_addchdir_np(&actions, workPath),
      posix_spawnattr_setflags(
        &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)),
      posix_spawnattr_setpgroup(&attributes, 0),
    ]
    guard configured.allSatisfy({ $0 == 0 }) else {
      closeAll()
      return result(.launchFailed)
    }

    let arguments =
      [sandboxTool, "-p", profile(workDirectory: workPath, network: hook.network)]
      + [
        "/bin/sh", "-c",
        wrapper(
          fileBlocks: limits.fileBlocks, cpuSeconds: Int(hook.timeoutSeconds.rounded(.up)) + 1),
        hook.command,
      ] + hook.args
    let environment = ["PATH=\(path)", "HOME=\(NSHomeDirectory())", "LANG=en_US.UTF-8"]
    var pid: pid_t = 0
    let spawned: Int32? = withCStrings(arguments) { argv in
      withCStrings(environment) { envp in
        startGuard {
          let now = DispatchTime.now().uptimeNanoseconds
          if now >= deadline { return Self.notStartedLate }
          if cancelled() { return Self.notStartedCancelled }
          return posix_spawn(&pid, sandboxTool, &actions, &attributes, argv, envp)
        }
      }
    }
    close(inbound[0])
    close(outbound[1])
    close(limitStatus[1])
    inbound[0] = -1
    outbound[1] = -1
    limitStatus[1] = -1
    guard let spawned, spawned != Self.notStartedCancelled else {
      closeAll()
      return result(.cancelled)
    }
    guard spawned != Self.notStartedLate else {
      closeAll()
      return result(expired)
    }
    guard spawned == 0 else {
      closeAll()
      return result(.launchFailed)
    }

    var pending = input
    var failure: HookFailure?
    var counted = 0
    var captured = Data()
    var readOpen = true
    var tick = 0
    var buffer = [UInt8](repeating: 0, count: 65_536)

    func pump() {
      if writeFD >= 0 {
        if pending.isEmpty {
          close(writeFD)
          writeFD = -1
        } else {
          let written = pending.withUnsafeBytes { write(writeFD, $0.baseAddress, $0.count) }
          if written > 0 {
            pending.removeFirst(written)
          } else if written < 0, errno != EAGAIN, errno != EINTR {
            close(writeFD)
            writeFD = -1
          }
        }
      }
      var budget = readBudget
      while readOpen, budget > 0 {
        let count = read(readFD, &buffer, min(buffer.count, budget))
        if count > 0 {
          budget -= count
          counted += count
          if captureOutput, captured.count <= limits.outputBytes {
            captured.append(contentsOf: buffer[0..<count])
          }
        } else if count == 0 {
          readOpen = false
        } else if errno != EINTR {
          break
        }
      }
    }

    func leaderExited() -> Bool {
      var info = siginfo_t()
      return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid != 0
    }

    while true {
      if cancelled() {
        failure = .cancelled
        break
      }
      if DispatchTime.now().uptimeNanoseconds >= deadline {
        failure = expired
        break
      }
      var descriptors = [pollfd(fd: readOpen ? readFD : -1, events: Int16(POLLIN), revents: 0)]
      if writeFD >= 0 {
        descriptors.append(pollfd(fd: writeFD, events: Int16(POLLOUT), revents: 0))
      }
      _ = poll(&descriptors, nfds_t(descriptors.count), 10)
      pump()
      if leaderExited() { break }
      if captureOutput, captured.count > limits.outputBytes {
        failure = .outputTooLarge
      } else {
        tick += 1
        if tick % 5 == 0, residentBytes(ofTreeAt: pid) > limits.memoryBytes {
          failure = .memoryLimit
        }
      }
      if failure != nil { break }
    }
    if failure == nil, DispatchTime.now().uptimeNanoseconds >= deadline { failure = expired }
    var incomplete = !stopTree(leader: pid)
    var info = siginfo_t()
    var exited = false
    let cleanupDeadline = DispatchTime.now().uptimeNanoseconds + Self.cleanupWaitNanoseconds
    while DispatchTime.now().uptimeNanoseconds < cleanupDeadline {
      if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid != 0 {
        exited = true
        break
      }
      usleep(5_000)
    }
    if !exited { incomplete = true }
    pump()
    var limitsFailed = false
    var statusByte: UInt8 = 0
    if read(statusFD, &statusByte, 1) > 0 { limitsFailed = true }
    if writeFD >= 0 { close(writeFD) }
    close(readFD)
    close(statusFD)
    writeFD = -1
    readFD = -1
    statusFD = -1
    if exited {
      reap(pid)
    } else {
      let leader = pid
      DispatchQueue.global(qos: .utility).async { reap(leader) }
    }

    let code: Int32? =
      exited ? (info.si_code == CLD_EXITED ? info.si_status : 128 + info.si_status) : nil
    if limitsFailed { failure = .limitsFailed }
    if failure == nil, let code, code != 0 { failure = .exitCode }
    if failure == nil, captureOutput {
      if counted > limits.outputBytes {
        failure = .outputTooLarge
      } else if let text = String(data: captured, encoding: .utf8) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
          failure = .emptyOutput
        } else {
          return result(
            nil, exit: code, bytes: counted, output: trimmed, cleanupIncomplete: incomplete)
        }
      } else {
        failure = .invalidOutput
      }
    }
    return result(failure, exit: code, bytes: counted, cleanupIncomplete: incomplete)
  }

  @discardableResult
  private static func reap(_ pid: pid_t) -> Bool {
    var status: Int32 = 0
    while true {
      let answer = waitpid(pid, &status, 0)
      if answer == pid { return true }
      if answer < 0, errno == EINTR { continue }
      return false
    }
  }

  struct Member: Equatable {
    let pid: pid_t
    let started: UInt64
    let parent: pid_t
    let group: pid_t
  }

  private static func info(of pid: pid_t) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return info
  }

  private static func started(_ info: proc_bsdinfo) -> UInt64 {
    info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
  }

  private static func pids(
    resultIsCount: Bool = false, _ call: (UnsafeMutablePointer<pid_t>, Int32) -> Int32
  ) -> [pid_t] {
    var capacity = 512
    while true {
      var buffer = [pid_t](repeating: 0, count: capacity)
      let size = Int32(capacity * MemoryLayout<pid_t>.size)
      let answer = buffer.withUnsafeMutableBufferPointer { call($0.baseAddress!, size) }
      guard answer > 0 else { return [] }
      let count = resultIsCount ? Int(answer) : Int(answer) / MemoryLayout<pid_t>.size
      if count < capacity || capacity >= 65_536 { return buffer.prefix(count).filter { $0 > 0 } }
      capacity *= 2
    }
  }

  static func tree(root: pid_t) -> [Member] {
    guard let rootInfo = info(of: root) else { return [] }
    let leader = Member(
      pid: root, started: started(rootInfo), parent: pid_t(rootInfo.pbi_ppid),
      group: pid_t(rootInfo.pbi_pgid))
    var members = [leader]
    var seen: Set<pid_t> = [root]
    for pid in pids({ proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(root), $0, $1) })
    where seen.insert(pid).inserted {
      guard let found = info(of: pid), pid_t(found.pbi_pgid) == root else { continue }
      members.append(
        Member(
          pid: pid, started: started(found), parent: pid_t(found.pbi_ppid),
          group: pid_t(found.pbi_pgid)))
    }
    var index = 0
    while index < members.count, seen.count < 8192 {
      let parent = members[index]
      for pid in pids(resultIsCount: true, { proc_listchildpids(parent.pid, $0, $1) })
      where seen.insert(pid).inserted {
        guard let found = info(of: pid), pid_t(found.pbi_ppid) == parent.pid,
          started(found) >= parent.started
        else { continue }
        members.append(
          Member(
            pid: pid, started: started(found), parent: parent.pid, group: pid_t(found.pbi_pgid)))
      }
      index += 1
    }
    return members
  }

  static func isSame(_ member: Member) -> Bool {
    guard let now = info(of: member.pid), started(now) == member.started else { return false }
    return pid_t(now.pbi_ppid) == member.parent || pid_t(now.pbi_pgid) == member.group
  }

  @discardableResult
  static func signalIfSame(_ member: Member, _ signal: Int32 = SIGKILL) -> Bool {
    guard isSame(member) else { return false }
    return kill(member.pid, signal) == 0
  }

  private static func stopTree(leader: pid_t) -> Bool {
    for _ in 0..<5 {
      let found = tree(root: leader).filter { $0.pid != leader }
      killpg(leader, SIGKILL)
      for member in found { signalIfSame(member) }
      if found.isEmpty { return true }
      usleep(2_000)
    }
    return tree(root: leader).filter { $0.pid != leader }.isEmpty
  }

  private static func residentBytes(ofTreeAt root: pid_t) -> UInt64 {
    tree(root: root).reduce(0) { total, member in
      var info = proc_taskinfo()
      let size = Int32(MemoryLayout<proc_taskinfo>.size)
      guard proc_pidinfo(member.pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return total }
      return total + info.pti_resident_size
    }
  }

  private static func withCStrings<T>(
    _ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T
  ) -> T {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers { free(pointer) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
  }
}
