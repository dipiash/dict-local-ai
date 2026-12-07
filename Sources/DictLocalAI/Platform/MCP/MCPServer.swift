import CoreFoundation
import Foundation

@MainActor
struct MCPBackend {
  struct Status: Equatable {
    var version: String
    var modelsReady: Bool
    var mcpEnabled: Bool
  }
  var isEnabled: () -> Bool
  var status: () -> Status
  var transcribeFile: (String) async throws -> MCPTranscription
}

struct MCPTranscription: Encodable, Equatable {
  struct Segment: Encodable, Equatable {
    var start: Double
    var end: Double
    var speaker: String?
    var text: String
    var channel: String?
  }
  var text: String
  var duration: Double
  var segments: [Segment]
  var warnings: [String]
  var failed = false

  private enum CodingKeys: String, CodingKey { case text, duration, segments, warnings }
}

struct MCPToolError: Error, Equatable {
  enum Code: String {
    case disabled, busy
    case badArguments = "bad_arguments"
    case failed
  }
  let code: Code
  let message: String

  static let busy = MCPToolError(
    code: .busy,
    message:
      "Dict Local AI is busy with a recording or another transcription. Try again later.")
}

struct MCPLineSplitter {
  enum Item: Equatable {
    case line(String)
    case tooLong
    case badEncoding
  }
  static let limit = 1_048_576
  private var buffer = Data()
  private var skipping = false
  var bufferedCount: Int { buffer.count }

  mutating func feed(_ bytes: Data) -> [Item] {
    var items: [Item] = []
    for byte in bytes {
      if byte == 0x0A {
        if skipping {
          skipping = false
        } else if !buffer.isEmpty {
          items.append(String(data: buffer, encoding: .utf8).map { .line($0) } ?? .badEncoding)
        }
        buffer.removeAll(keepingCapacity: true)
      } else if !skipping {
        buffer.append(byte)
        if buffer.count > Self.limit {
          buffer = Data()
          skipping = true
          items.append(.tooLong)
        }
      }
    }
    return items
  }
}

@MainActor
final class MCPServer {
  static let supportedVersions = ["2025-11-25", "2025-06-18", "2024-11-05"]
  static let serverName = "dict-local-ai"
  static let instructions =
    "Local speech recognition. transcribe_file turns an audio or video file into text."
  static let maximumInFlight = 16

  private struct Running {
    let key: String
    let id: Any
    let started: Double
    let task: Task<MCPTranscription, Error>
    var cancelled = false
  }

  private enum Prepared {
    case reply(String?)
    case long
  }

  private let backend: MCPBackend
  private let log: (String, String) -> Void
  private var running: Running?
  var endGrace: Duration = .seconds(5)

  init(backend: MCPBackend, log: @escaping (String, String) -> Void) {
    self.backend = backend
    self.log = log
  }

  static let tools: [[String: Any]] = [
    [
      "name": "transcribe_file",
      "title": "Transcribe a file",
      "description":
        "Transcribes an audio or video file with the speech models on this Mac and returns the text and the segments with speakers. The recognition is local. The text goes to the MCP client, and to the hooks of the app when they are turned on. Long files take time.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "path": ["type": "string", "description": "Absolute path to the audio or video input."]
        ],
        "required": ["path"],
        "additionalProperties": false,
      ] as [String: Any],
      "annotations": ["readOnlyHint": true, "openWorldHint": false],
    ],
    [
      "name": "status",
      "title": "Status of Dict Local AI",
      "description":
        "Returns the app version, whether the recognition models are installed, and whether MCP access is on.",
      "inputSchema": ["type": "object", "additionalProperties": false] as [String: Any],
      "annotations": ["readOnlyHint": true, "openWorldHint": false],
    ],
  ]

  func serve(
    _ items: AsyncStream<MCPLineSplitter.Item>, write: @escaping @MainActor (String) -> Void,
    release: @escaping @MainActor () -> Void
  ) async {
    var finisher: Task<Void, Never>?
    for await item in items {
      switch prepare(item) {
      case .reply(let reply):
        if let reply { write(reply) }
        release()
      case .long:
        finisher = Task { @MainActor in
          if let reply = await self.finish() { write(reply) }
          release()
        }
      }
    }
    cancelActiveRequests()
    let deadline = ContinuousClock.now + endGrace
    while running != nil, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(10))
    }
    if running == nil { await finisher?.value }
  }

  var trackedTaskCount: Int { running == nil ? 0 : 1 }

  func handle(line: String) async -> String? {
    switch prepare(.line(line)) {
    case .reply(let reply): return reply
    case .long: return await finish()
    }
  }

  private func prepare(_ item: MCPLineSplitter.Item) -> Prepared {
    switch item {
    case .line(let line): return prepare(line: line)
    case .tooLong:
      return .reply(
        Self.encode(Self.failure(id: NSNull(), code: -32700, message: "Message too long")))
    case .badEncoding:
      return .reply(Self.encode(Self.failure(id: NSNull(), code: -32700, message: "Parse error")))
    }
  }

  private func prepare(line: String) -> Prepared {
    guard let data = line.data(using: .utf8),
      let parsed = try? JSONSerialization.jsonObject(with: data)
    else {
      return .reply(Self.encode(Self.failure(id: NSNull(), code: -32700, message: "Parse error")))
    }
    guard let object = parsed as? [String: Any] else {
      return .reply(
        Self.encode(Self.failure(id: NSNull(), code: -32600, message: "Invalid Request")))
    }
    if object["result"] != nil || object["error"] != nil { return .reply(nil) }
    guard object["jsonrpc"] as? String == "2.0", let method = object["method"] as? String else {
      return .reply(
        Self.encode(
          Self.failure(id: Self.validID(object["id"]), code: -32600, message: "Invalid Request")))
    }
    guard object.keys.contains("id") else {
      if method == "notifications/cancelled" { cancel(params: object["params"] as? [String: Any]) }
      return .reply(nil)
    }
    guard let id = object["id"], Self.isValidID(id) else {
      return .reply(
        Self.encode(Self.failure(id: NSNull(), code: -32600, message: "Invalid Request")))
    }
    if let value = object["params"], !(value is [String: Any]) {
      if method == "tools/call" { log("call", "tool=unknown ms=0 result=invalid") }
      return .reply(Self.encode(Self.failure(id: id, code: -32602, message: "Invalid params")))
    }
    let params = object["params"] as? [String: Any] ?? [:]
    let reply: [String: Any]
    switch method {
    case "initialize": reply = initialize(id: id, params: params)
    case "ping": reply = Self.success(id: id, result: [:])
    case "tools/list":
      reply = Self.success(id: id, result: ["tools": backend.isEnabled() ? Self.tools : []])
    case "tools/call":
      guard let immediate = call(id: id, params: params) else { return .long }
      reply = immediate
    default: reply = Self.failure(id: id, code: -32601, message: "Method not found")
    }
    return .reply(Self.encode(reply))
  }

  private func cancel(params: [String: Any]?) {
    guard let requestID = params?["requestId"], Self.isValidID(requestID),
      running?.key == Self.key(requestID)
    else { return }
    cancelActiveRequests()
  }

  private func cancelActiveRequests() {
    guard running != nil else { return }
    running?.cancelled = true
    running?.task.cancel()
  }

  private func initialize(id: Any, params: [String: Any]) -> [String: Any] {
    let asked = params["protocolVersion"] as? String ?? ""
    let version = Self.supportedVersions.contains(asked) ? asked : Self.supportedVersions[0]
    log("initialize", "version=\(version)")
    return Self.success(
      id: id,
      result: [
        "protocolVersion": version,
        "capabilities": ["tools": ["listChanged": false]],
        "serverInfo": ["name": Self.serverName, "version": backend.status().version],
        "instructions": Self.instructions,
      ])
  }

  private func logCall(_ tool: String, since started: Double, _ code: String) {
    let milliseconds = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
    log("call", "tool=\(tool) ms=\(milliseconds) result=\(code)")
  }

  private func call(id: Any, params: [String: Any]) -> [String: Any]? {
    let started = ProcessInfo.processInfo.systemUptime
    var tool = "unknown"
    var code = "ok"
    var registered = false
    defer { if !registered { logCall(tool, since: started, code) } }
    guard let name = params["name"] as? String, !name.isEmpty else {
      code = "invalid"
      return Self.failure(id: id, code: -32602, message: "Missing tool name")
    }
    guard Self.tools.contains(where: { $0["name"] as? String == name }) else {
      code = "invalid"
      return Self.failure(id: id, code: -32602, message: "Unknown tool")
    }
    tool = name
    if let value = params["arguments"], !(value is [String: Any]) {
      code = "invalid"
      return Self.failure(id: id, code: -32602, message: "The arguments must be an object")
    }
    guard backend.isEnabled() else {
      code = MCPToolError.Code.disabled.rawValue
      return Self.toolFailure(
        id: id,
        "MCP access is turned off in Dict Local AI. Turn on Settings > MCP > Allow MCP clients.")
    }
    if name == "status" {
      let status = backend.status()
      return Self.toolResult(
        id: id,
        [
          "version": status.version, "models_ready": status.modelsReady,
          "mcp_enabled": status.mcpEnabled,
        ])
    }
    let arguments = params["arguments"] as? [String: Any]
    guard let path = arguments?["path"] as? String, !path.isEmpty else {
      code = MCPToolError.Code.badArguments.rawValue
      return Self.toolFailure(id: id, "The argument path is required.")
    }
    guard running == nil else {
      code = MCPToolError.Code.busy.rawValue
      return Self.toolFailure(id: id, MCPToolError.busy.message)
    }
    let backend = backend
    let task = Task { @MainActor in try await backend.transcribeFile(path) }
    running = Running(key: Self.key(id), id: id, started: started, task: task)
    registered = true
    return nil
  }

  private func finish() async -> String? {
    guard let current = running else { return nil }
    let outcome = await current.task.result
    let cancelled = running?.cancelled ?? false
    running = nil
    let id = current.id
    if cancelled {
      logCall("transcribe_file", since: current.started, "cancelled")
      return nil
    }
    var code = "ok"
    defer { logCall("transcribe_file", since: current.started, code) }
    let reply: [String: Any]
    switch outcome {
    case .success(let result):
      let encoder = JSONEncoder()
      encoder.keyEncodingStrategy = .convertToSnakeCase
      if let object = try? JSONSerialization.jsonObject(with: encoder.encode(result)) {
        if result.failed { code = MCPToolError.Code.failed.rawValue }
        reply = Self.toolResult(id: id, object, isError: result.failed)
      } else {
        code = MCPToolError.Code.failed.rawValue
        reply = Self.toolFailure(id: id, "The result could not be made.")
      }
    case .failure(let error as MCPToolError):
      code = error.code.rawValue
      reply = Self.toolFailure(id: id, error.message)
    case .failure:
      code = MCPToolError.Code.failed.rawValue
      reply = Self.toolFailure(id: id, "The file could not be transcribed.")
    }
    return Self.encode(reply)
  }

  private static func isValidID(_ id: Any) -> Bool {
    if id is String { return true }
    guard let number = id as? NSNumber else { return false }
    return CFGetTypeID(number) != CFBooleanGetTypeID() && !CFNumberIsFloatType(number)
  }

  private static func validID(_ id: Any?) -> Any {
    guard let id, isValidID(id) else { return NSNull() }
    return id
  }

  private static func key(_ id: Any) -> String {
    id is String ? "s:\(id)" : "n:\(id)"
  }

  private static func success(id: Any, result: [String: Any]) -> [String: Any] {
    ["jsonrpc": "2.0", "id": id, "result": result]
  }

  private static func failure(id: Any, code: Int, message: String) -> [String: Any] {
    ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
  }

  private static func toolResult(id: Any, _ structured: Any, isError: Bool = false) -> [String: Any]
  {
    let text =
      (try? JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys]))
      .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    return success(
      id: id,
      result: [
        "content": [["type": "text", "text": text]], "structuredContent": structured,
        "isError": isError,
      ])
  }

  private static func toolFailure(id: Any, _ message: String) -> [String: Any] {
    success(id: id, result: ["content": [["type": "text", "text": message]], "isError": true])
  }

  private static func encode(_ message: [String: Any]) -> String? {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}
