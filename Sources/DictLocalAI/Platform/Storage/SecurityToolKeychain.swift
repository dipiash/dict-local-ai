import Foundation

struct SecurityToolKeychain: Sendable {
  enum Status: Equatable, Sendable {
    case ok, notFound, duplicate, denied, unavailable
  }

  struct Outcome: Equatable, Sendable {
    let exitCode: Int32
    let output: String
    let error: String
  }

  typealias Run = @Sendable (_ arguments: [String], _ stdin: String?) -> Outcome?

  static let tool = "/usr/bin/security"
  static let timeoutSeconds = 30.0

  let keychainPath: String
  let run: Run

  init(
    keychainPath: String = NSHomeDirectory() + "/Library/Keychains/login.keychain-db",
    run: @escaping Run = SecurityToolKeychain.runTool
  ) {
    self.keychainPath = keychainPath
    self.run = run
  }

  static func status(_ outcome: Outcome?) -> Status {
    guard let outcome else { return .unavailable }
    switch outcome.exitCode {
    case 0: return .ok
    case 44: return outcome.error.contains("could not be found") ? .notFound : .unavailable
    case 45: return .duplicate
    case 51, 128: return .denied
    default: return .unavailable
    }
  }

  private var isKeychainFile: Bool {
    guard let handle = FileHandle(forReadingAtPath: keychainPath) else { return false }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: 4)).map { $0 == Data("kych".utf8) } ?? false
  }

  func read(service: String, account: String) -> (Status, String?) {
    guard isKeychainFile else { return (.unavailable, nil) }
    let outcome = run(
      ["find-generic-password", "-s", service, "-a", account, "-w", keychainPath], nil)
    let status = Self.status(outcome)
    guard status == .ok, let outcome else { return (status, nil) }
    let text = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? (.unavailable, nil) : (.ok, text)
  }

  func add(service: String, account: String, secret: String) -> Status {
    guard isKeychainFile,
      [service, account, secret, keychainPath].allSatisfy(Self.isQuotable)
    else { return .unavailable }
    let line =
      "add-generic-password -s \"\(service)\" -a \"\(account)\" -T \(Self.tool) -w \(secret) "
      + "\"\(keychainPath)\"\n"
    return Self.status(run(["-i"], line))
  }

  func delete(service: String, account: String) -> Status {
    guard isKeychainFile else { return .unavailable }
    let status = Self.status(
      run(["delete-generic-password", "-s", service, "-a", account, keychainPath], nil))
    return status == .notFound ? .ok : status
  }

  private static func isQuotable(_ text: String) -> Bool {
    !text.isEmpty && !text.contains { "\"\\\n\r$`".contains($0) }
  }

  static func runTool(arguments: [String], stdin: String?) -> Outcome? {
    if Thread.isMainThread { DiagnosticLog.shared.event("keychain", "main_thread_call") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let input = Pipe()
    let output = Pipe()
    let error = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = error
    do { try process.run() } catch { return nil }
    if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
    try? input.fileHandleForWriting.close()
    let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timer)
    let outData = output.fileHandleForReading.readDataToEndOfFile()
    let errData = error.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    timer.cancel()
    guard process.terminationReason == .exit else { return nil }
    return Outcome(
      exitCode: process.terminationStatus,
      output: String(decoding: outData, as: UTF8.self),
      error: String(decoding: errData, as: UTF8.self))
  }
}
