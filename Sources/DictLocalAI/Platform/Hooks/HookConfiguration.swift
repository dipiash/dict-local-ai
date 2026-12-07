import Foundation

enum HookEvent: String, Codable, CaseIterable, Sendable {
  case dictationBeforeInsert = "dictation.before_insert"
  case dictationInserted = "dictation.inserted"
  case meetingSaved = "meeting.saved"
  case fileTranscribed = "file.transcribed"

  var replacesText: Bool { self == .dictationBeforeInsert }
  var maximumTimeoutSeconds: Double { replacesText ? 4 : 30 }

  var mode: String {
    switch self {
    case .dictationBeforeInsert, .dictationInserted: "dictation"
    case .meetingSaved: "meeting"
    case .fileTranscribed: "file"
    }
  }
}

enum HookFailure: String, Sendable, Equatable {
  case commandUnavailable = "command_unavailable"
  case sandboxUnavailable = "sandbox_unavailable"
  case launchFailed = "launch_failed"
  case timeout
  case exitCode = "exit_code"
  case emptyOutput = "empty_output"
  case outputTooLarge = "output_too_large"
  case invalidOutput = "invalid_output"
  case memoryLimit = "memory_limit"
  case limitsFailed = "limits_failed"
  case chainTimeout = "chain_timeout"
  case cancelled
}

struct HookDefinition: Decodable, Equatable, Sendable {
  var event: HookEvent
  var command: String
  var args: [String]
  var timeoutSeconds: Double
  var network: Bool
  var enabled: Bool

  private enum CodingKeys: String, CodingKey {
    case event, command, args, timeoutSeconds, network, enabled
  }

  init(
    event: HookEvent, command: String, args: [String] = [], timeoutSeconds: Double? = nil,
    network: Bool = false, enabled: Bool = true
  ) {
    self.event = event
    self.command = command
    self.args = args
    self.timeoutSeconds = timeoutSeconds ?? event.maximumTimeoutSeconds
    self.network = network
    self.enabled = enabled
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      event: try values.decode(HookEvent.self, forKey: .event),
      command: try values.decode(String.self, forKey: .command),
      args: try values.decodeIfPresent([String].self, forKey: .args) ?? [],
      timeoutSeconds: try values.decodeIfPresent(Double.self, forKey: .timeoutSeconds),
      network: try values.decodeIfPresent(Bool.self, forKey: .network) ?? false,
      enabled: try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true)
  }
}

enum HookConfigurationError: Error, Equatable {
  case unreadable
  case invalid
  case relativeCommand(index: Int)
  case timeoutOutOfRange(index: Int)

  var code: String {
    switch self {
    case .unreadable: "unreadable"
    case .invalid: "invalid"
    case .relativeCommand: "relative_command"
    case .timeoutOutOfRange: "timeout"
    }
  }
}

struct HookConfigurationFile: Sendable {
  static let maximumBytes = 262_144
  let url: URL

  private struct Document: Decodable { let hooks: [HookDefinition] }

  init(directory: URL) {
    url = directory.appendingPathComponent("hooks.json")
  }

  struct Fingerprint: Equatable, Sendable {
    let device: Int
    let inode: Int
    let size: Int
    let seconds: Int
    let nanoseconds: Int

    fileprivate init(_ info: stat) {
      device = Int(info.st_dev)
      inode = Int(info.st_ino)
      size = Int(info.st_size)
      seconds = Int(info.st_mtimespec.tv_sec)
      nanoseconds = Int(info.st_mtimespec.tv_nsec)
    }
  }

  struct Loaded: Sendable {
    let result: Result<[HookDefinition], HookConfigurationError>
    let fingerprint: Fingerprint?
  }

  func stamp() -> Fingerprint? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return Fingerprint(info)
  }

  func load() -> Result<[HookDefinition], HookConfigurationError> { read().result }

  func read() -> Loaded {
    let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    if descriptor < 0 {
      return Loaded(
        result: errno == ENOENT ? .success([]) : .failure(.unreadable), fingerprint: nil)
    }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      return Loaded(result: .failure(.unreadable), fingerprint: nil)
    }
    return Loaded(result: parse(descriptor), fingerprint: Fingerprint(info))
  }

  private func parse(_ descriptor: Int32) -> Result<[HookDefinition], HookConfigurationError> {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while data.count <= Self.maximumBytes {
      let count = Darwin.read(
        descriptor, &buffer, min(buffer.count, Self.maximumBytes + 1 - data.count))
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { return .failure(.unreadable) }
      if count == 0 { break }
      data.append(contentsOf: buffer[0..<count])
    }
    if data.count > Self.maximumBytes { return .failure(.invalid) }
    guard let document = try? JSONDecoder().decode(Document.self, from: data) else {
      return .failure(.invalid)
    }
    for (index, hook) in document.hooks.enumerated() {
      guard hook.command.hasPrefix("/") else { return .failure(.relativeCommand(index: index)) }
      guard hook.timeoutSeconds > 0, hook.timeoutSeconds <= hook.event.maximumTimeoutSeconds
      else { return .failure(.timeoutOutOfRange(index: index)) }
    }
    return .success(document.hooks)
  }

  func createIfMissing() throws {
    guard !FileManager.default.fileExists(atPath: url.path) else { return }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try Data("{\n  \"hooks\": []\n}\n".utf8).write(to: url, options: .atomic)
  }
}
