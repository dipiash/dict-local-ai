import DictApplication
import DictCore
import Foundation
import XCTest

@testable import DictLocalAI

private struct FakeRecognizer: FileRecognizing {
  var segments: [TranscriptSegment]
  var output: FileRecognitionOutput?
  func transcribeFile(
    _ url: URL, session: RecognitionSession, identifySpeakers: Bool, compareChunks: Bool,
    update: @escaping @MainActor @Sendable (Double, Double, [TranscriptSegment]) -> Void,
    stage: @escaping @MainActor @Sendable (String) -> Void
  ) async throws -> FileRecognitionOutput {
    if let output { return output }
    return FileRecognitionOutput(
      segments: segments, diarizationMethod: "asr-only", audit: nil, asrWarnings: [],
      splitCandidates: [])
  }
}

@MainActor
final class MCPServerTests: IsolatedTestCase {
  private var directory: URL!
  private var enabled = true
  private var logLines: [String] = []
  private var hookLog: [String] = []
  private var recognizerCalls = 0
  private let segments = [
    TranscriptSegment(start: 0, end: 1.5, text: "hello there", speakerID: "1"),
    TranscriptSegment(start: 1.5, end: 3, text: "general", speakerID: "2"),
  ]

  override func setUp() async throws {
    try await super.setUp()
    directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("dict-mcp-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    enabled = true
    logLines = []
    hookLog = []
    recognizerCalls = 0
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
    try await super.tearDown()
  }

  private func makeHooks(body: String? = nil) throws -> HookService {
    let script = directory.appendingPathComponent("hook.sh")
    let check =
      "in=$(cat); echo \"$in\" | grep -q '\"event\":\"file.transcribed\"' || exit 3"
    try Data("#!/bin/sh\n\(body ?? check)\n".utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let configuration: [String: Any] = [
      "hooks": [["event": "file.transcribed", "command": script.path, "args": [String]()]]
    ]
    try JSONSerialization.data(withJSONObject: configuration)
      .write(to: directory.appendingPathComponent("hooks.json"))
    return HookService(
      file: HookConfigurationFile(directory: directory), isEnabled: { true },
      log: { [unowned self] in hookLog.append("[\($0)] \($1) \($2)") })
  }

  private func makeServer(hooks: HookService? = nil) throws -> MCPServer {
    let service = try hooks ?? makeHooks()
    let backend = MCPLiveBackend.make(
      directory: directory, hooks: service,
      makeRecognizer: { [unowned self] _ in
        recognizerCalls += 1
        return FakeRecognizer(segments: segments)
      },
      isEnabled: { [unowned self] in enabled })
    return MCPServer(backend: backend, log: { [unowned self] in logLines.append("\($0) \($1)") })
  }

  private func send(_ server: MCPServer, _ message: [String: Any]) async throws -> [String: Any]? {
    let line = String(
      data: try JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
    guard let reply = await server.handle(line: line) else { return nil }
    return try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
  }

  private func request(
    _ method: String, _ params: [String: Any] = [:], id: Int = 1
  ) -> [String: Any] {
    ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
  }

  private func result(
    _ server: MCPServer, _ method: String, _ params: [String: Any] = [:]
  ) async throws -> [String: Any] {
    let reply = try await send(server, request(method, params))
    return try XCTUnwrap(reply?["result"] as? [String: Any])
  }

  private func error(
    _ server: MCPServer, _ method: String, _ params: [String: Any] = [:]
  ) async throws -> [String: Any] {
    let reply = try await send(server, request(method, params))
    return try XCTUnwrap(reply?["error"] as? [String: Any])
  }

  private func call(
    _ server: MCPServer, _ tool: String, _ arguments: [String: Any] = [:]
  ) async throws -> [String: Any] {
    let reply = try await send(
      server, request("tools/call", ["name": tool, "arguments": arguments]))
    return try XCTUnwrap(try XCTUnwrap(reply)["result"] as? [String: Any])
  }

  private func text(of result: [String: Any]) -> String {
    ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
  }

  private func audioFile(name: String = "talk.m4a") throws -> URL {
    let url = directory.appendingPathComponent(name)
    try VideoFixture.write(url, type: .m4a, seconds: 2, tones: [440], video: false)
    return url
  }

  func testInitializeAnswersWithTheClientVersionWhenKnownAndTheLatestOtherwise() async throws {
    let server = try makeServer()
    for (asked, expected) in [
      ("2025-06-18", "2025-06-18"), ("2024-11-05", "2024-11-05"), ("1999-01-01", "2025-11-25"),
      ("2025-03-26", "2025-11-25"),
    ] {
      let result = try await self.result(server, "initialize", ["protocolVersion": asked])
      XCTAssertEqual(result["protocolVersion"] as? String, expected)
      XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
      XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "dict-local-ai")
    }
  }

  func testInitializedNotificationGetsNoReply() async throws {
    let server = try makeServer()
    let reply = try await send(
      server, ["jsonrpc": "2.0", "method": "notifications/initialized"])
    XCTAssertNil(reply)
  }

  func testToolsListIsEmptyWhileMCPIsOffAndHasBothToolsWhenOn() async throws {
    let server = try makeServer()
    enabled = false
    var result = try await self.result(server, "tools/list")
    XCTAssertEqual((result["tools"] as? [Any])?.count, 0)
    enabled = true
    result = try await self.result(server, "tools/list")
    let names = (result["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
    XCTAssertEqual(names, ["transcribe_file", "status"])
  }

  func testNoToolGivesAccessToHistoryPeopleVoiceOrDictation() {
    let names = MCPServer.tools.compactMap { $0["name"] as? String }
    XCTAssertEqual(Set(names), ["transcribe_file", "status"])
  }

  func testCallWhileOffIsAToolErrorAndRunsNothing() async throws {
    let server = try makeServer()
    enabled = false
    let file = try audioFile()
    let result = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertTrue(text(of: result).contains("turned off"))
    XCTAssertEqual(recognizerCalls, 0)
    let status = try await call(server, "status")
    XCTAssertEqual(status["isError"] as? Bool, true)
  }

  func testStatusReportsVersionModelsAndSwitch() async throws {
    let server = try makeServer()
    let result = try await call(server, "status")
    let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    XCTAssertEqual(structured["mcp_enabled"] as? Bool, true)
    XCTAssertNotNil(structured["models_ready"] as? Bool)
    XCTAssertFalse((structured["version"] as? String ?? "").isEmpty)
  }

  func testUnknownMethodToolAndBrokenInputAreProtocolErrors() async throws {
    let server = try makeServer()
    var failure = try await error(server, "resources/list")
    XCTAssertEqual(failure["code"] as? Int, -32601)
    failure = try await error(server, "server/discover")
    XCTAssertEqual(failure["code"] as? Int, -32601)
    failure = try await error(server, "tools/call", ["name": "history"])
    XCTAssertEqual(failure["code"] as? Int, -32602)
    let broken = await server.handle(line: "{not json")
    XCTAssertTrue(try XCTUnwrap(broken).contains("-32700"))
    let invalid = await server.handle(line: "[1,2]")
    XCTAssertTrue(try XCTUnwrap(invalid).contains("-32600"))
    let echo = await server.handle(line: #"{"jsonrpc":"2.0","id":3,"result":{}}"#)
    XCTAssertNil(echo)
  }

  func testPingIsAnswered() async throws {
    let server = try makeServer()
    let result = try await self.result(server, "ping")
    XCTAssertTrue(result.isEmpty)
  }

  func testTranscribeReturnsTextAndSegmentsWithoutPathsAndTellsTheHooks() async throws {
    let server = try makeServer()
    let file = try audioFile()
    let result = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(result["isError"] as? Bool, false)
    let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    XCTAssertEqual(structured["text"] as? String, "hello there general")
    let parts = try XCTUnwrap(structured["segments"] as? [[String: Any]])
    XCTAssertEqual(parts.count, 2)
    XCTAssertEqual(parts[0]["speaker"] as? String, "1")
    XCTAssertEqual(parts[1]["text"] as? String, "general")
    XCTAssertGreaterThan(structured["duration"] as? Double ?? 0, 1)
    let reply = text(of: result)
    XCTAssertFalse(reply.contains(directory.path), "no path in the reply")
    XCTAssertFalse(reply.contains("cache"))
    XCTAssertEqual(recognizerCalls, 1)
    XCTAssertEqual(hookLog.filter { $0.hasPrefix("[hooks] run") }.count, 1)
    XCTAssertTrue(hookLog.contains { $0.contains("reason=none") }, "\(hookLog)")
  }

  func testAFailedSpeakerSearchGivesTheSameTextWithoutSpeakersInTheAppTheCLIAndMCP() async throws {
    let failed = FileRecognitionOutput.speakerSearchFailed(
      tokens: [.init(time: 0.1, piece: " hello"), .init(time: 0.5, piece: " there")], duration: 3,
      warnings: [])
    let reason = L10n.text("recognition.speaker-search-failed")
    XCTAssertEqual(failed.segments.map(\.speakerID), [nil])
    XCTAssertEqual(failed.asrWarnings, [reason])
    XCTAssertFalse(reason.contains("/"))
    let hooks = try makeHooks()
    let file = try audioFile()
    let reportURL = directory.appendingPathComponent("failed-report.json")
    let code = await RecognitionCommandRunner.execute(
      RecognitionOptions(input: file.path, mode: .file, output: reportURL.path), hooks: hooks,
      makeRecognizer: { _ in FakeRecognizer(segments: [], output: failed) })
    XCTAssertEqual(code, RecognitionExitStatus.processing)
    let report = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: reportURL)) as? [String: Any])
    XCTAssertEqual(report["warnings"] as? [String], [reason])
    XCTAssertEqual(report["errors"] as? [String], [reason])
    let cliSegments = (report["segments"] as? [[String: Any]] ?? []).map { $0["text"] as? String }
    XCTAssertEqual(cliSegments, failed.segments.map(\.text))
    XCTAssertTrue(
      (report["segments"] as? [[String: Any]] ?? []).allSatisfy { $0["speaker"] == nil })
    let server = MCPServer(
      backend: MCPLiveBackend.make(
        directory: directory, hooks: hooks,
        makeRecognizer: { _ in FakeRecognizer(segments: [], output: failed) }, isEnabled: { true }),
      log: { _, _ in })
    let reply = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(reply["isError"] as? Bool, true)
    let structured = try XCTUnwrap(reply["structuredContent"] as? [String: Any])
    XCTAssertEqual(structured["warnings"] as? [String], [reason])
    let parts = try XCTUnwrap(structured["segments"] as? [[String: Any]])
    XCTAssertEqual(parts.map { $0["text"] as? String }, failed.segments.map(\.text))
    XCTAssertFalse(text(of: reply).contains(directory.path))
    XCTAssertNil(structured["failed"], "the flag is not part of the client contract")
    XCTAssertEqual(hookLog.filter { $0.hasPrefix("[hooks] run") }.count, 0, "\(hookLog)")
    XCTAssertTrue(parts.allSatisfy { $0["speaker"] == nil })
    let workflow = FileTranscriptionWorkflow(
      modes: ModeCoordinator(), writer: { throw CancellationError() })
    var transcript: FileTranscript? = workflow.makeTranscript(
      source: "a.wav", duration: 3, identifySpeakers: true)
    workflow.apply(failed, duration: 3, to: &transcript)
    let completion = workflow.finish(.success(()), transcript: &transcript, identifySpeakers: true)
    guard case .diarizationFailed(let error) = completion else {
      return XCTFail("\(completion)")
    }
    XCTAssertEqual(error.localizedDescription, reason)
    XCTAssertFalse(completion.sendsFileHook)
    XCTAssertEqual(transcript?.segments.map(\.text), failed.segments.map(\.text))
    XCTAssertEqual(transcript?.speakerRecognitionEnabled, false)
    XCTAssertNotEqual(transcript?.complete, true)
    XCTAssertTrue(completion.retryable)
  }

  func testCLIFileModeAndMCPGiveTheSameReportSegmentsAndOneHookEventEach() async throws {
    let hooks = try makeHooks()
    let server = try makeServer(hooks: hooks)
    let file = try audioFile()
    let reportURL = directory.appendingPathComponent("report.json")
    let code = await RecognitionCommandRunner.execute(
      RecognitionOptions(input: file.path, mode: .file, output: reportURL.path), hooks: hooks,
      makeRecognizer: { [segments] _ in FakeRecognizer(segments: segments) })
    XCTAssertEqual(code, RecognitionExitStatus.success)
    let report = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: reportURL)) as? [String: Any])
    let cliEvents = hookLog.filter { $0.hasPrefix("[hooks] run") }
    XCTAssertEqual(cliEvents.count, 1, "the CLI sends file.transcribed")
    XCTAssertTrue(cliEvents[0].contains("reason=none"), cliEvents[0])
    let result = try await call(server, "transcribe_file", ["path": file.path])
    let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
    let mcpEvents = hookLog.filter { $0.hasPrefix("[hooks] run") }
    XCTAssertEqual(mcpEvents.count, 2, "MCP sends the same event")
    XCTAssertEqual(
      mcpEvents[1].replacingOccurrences(of: #"ms=\d+"#, with: "", options: .regularExpression),
      cliEvents[0].replacingOccurrences(of: #"ms=\d+"#, with: "", options: .regularExpression))
    func key(_ items: [[String: Any]]?) -> [String] {
      (items ?? []).map {
        "\($0["start"] as? Double ?? -1)|\($0["end"] as? Double ?? -1)|\($0["speaker"] ?? "")|"
          + "\($0["text"] ?? "")"
      }
    }
    XCTAssertEqual(
      key(structured["segments"] as? [[String: Any]]), key(report["segments"] as? [[String: Any]]))
    XCTAssertEqual(
      (report["input"] as? [String: Any])?["duration"] as? Double,
      structured["duration"] as? Double)
  }

  func testTranscribeErrors() async throws {
    let server = try makeServer()
    var result = try await call(server, "transcribe_file", [:])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertTrue(text(of: result).contains("path"))
    result = try await call(server, "transcribe_file", ["path": "relative.m4a"])
    XCTAssertTrue(text(of: result).contains("absolute"))
    let missing = directory.appendingPathComponent("missing.m4a").path
    result = try await call(server, "transcribe_file", ["path": missing])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertTrue(text(of: result).contains("does not exist"))
    XCTAssertFalse(text(of: result).contains(directory.path))
    result = try await call(server, "transcribe_file", ["path": directory.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    let broken = directory.appendingPathComponent("broken.m4a")
    try Data("not audio".utf8).write(to: broken)
    result = try await call(server, "transcribe_file", ["path": broken.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertEqual(recognizerCalls, 0, "a bad file stops before the models load")
  }

  func testVideoWithoutSoundIsAToolErrorBeforeTheModelsLoad() async throws {
    let server = try makeServer()
    let video = directory.appendingPathComponent("silent.mp4")
    try VideoFixture.write(video, seconds: 1, tones: [], video: true)
    let result = try await call(server, "transcribe_file", ["path": video.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertFalse(text(of: result).isEmpty)
    XCTAssertEqual(recognizerCalls, 0)
  }

  func testBusyWhileTheAppHoldsTheLockInEitherOrderOfStart() async throws {
    let server = try makeServer()
    let file = try audioFile()
    let app = MCPExecutionLock.AppHold()
    app.modeChanged(active: true, in: directory) { _ in }
    await waitUntil { app.holds }
    XCTAssertTrue(app.holds)
    var result = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertTrue(text(of: result).contains("busy"))
    XCTAssertEqual(recognizerCalls, 0)
    app.modeChanged(active: false, in: directory) { _ in }
    XCTAssertFalse(app.holds)
    result = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(result["isError"] as? Bool, false)
    XCTAssertEqual(recognizerCalls, 1)
    let a = try XCTUnwrap(MCPExecutionLock.acquire(in: directory))
    var events: [String] = []
    app.modeChanged(active: true, in: directory) { events.append($0) }
    XCTAssertEqual(events, ["overlap"])
    await waitUntil { app.holds }
    XCTAssertTrue(app.holds)
    MCPExecutionLock.release(a)
    XCTAssertNil(MCPExecutionLock.acquire(in: directory), "B is busy while the mode goes on")
    result = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertEqual(recognizerCalls, 1)
    app.modeChanged(active: false, in: directory) { _ in }
    let b = MCPExecutionLock.acquire(in: directory)
    XCTAssertNotNil(b)
    b.map(MCPExecutionLock.release)
  }

  func testADictationThatStartsDuringTheLookOfMCPStillGetsItsLock() async throws {
    let app = MCPExecutionLock.AppHold()
    var events: [String] = []
    var heldInsideTheLook = true
    let a = try XCTUnwrap(
      MCPExecutionLock.acquire(in: directory) {
        app.modeChanged(active: true, in: directory) { events.append($0) }
        heldInsideTheLook = app.holds
      })
    XCTAssertFalse(heldInsideTheLook, "the app waits for the look to end")
    XCTAssertEqual(events, ["overlap"])
    await waitUntil { app.holds }
    XCTAssertTrue(app.holds, "the app got the lock for its mode after the look")
    MCPExecutionLock.release(a)
    XCTAssertNil(MCPExecutionLock.acquire(in: directory), "B is busy while the mode goes on")
    app.modeChanged(active: false, in: directory) { _ in }
    let b = MCPExecutionLock.acquire(in: directory)
    XCTAssertNotNil(b)
    b.map(MCPExecutionLock.release)
  }

  func testAModeThatEndsBeforeTheLockWasTakenLeavesNoLock() async throws {
    let app = MCPExecutionLock.AppHold()
    let a = try XCTUnwrap(
      MCPExecutionLock.acquire(in: directory) {
        app.modeChanged(active: true, in: directory) { _ in }
        app.modeChanged(active: false, in: directory) { _ in }
      })
    MCPExecutionLock.release(a)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertFalse(app.holds)
    assertLockFree()
  }

  func testOnlyOneOfManyAtOnceTakesTheLock() async throws {
    let results = await withTaskGroup(of: Int32?.self) { [directory = directory!] group in
      for _ in 0..<8 { group.addTask { MCPExecutionLock.acquire(in: directory) } }
      var all: [Int32?] = []
      for await value in group { all.append(value) }
      return all
    }
    let winners = results.compactMap { $0 }
    XCTAssertEqual(winners.count, 1)
    winners.forEach(MCPExecutionLock.release)
  }

  func testALockOfAnEndedProcessIsNotStaleAndAFailedRunFreesIt() async throws {
    let server = try makeServer()
    let broken = directory.appendingPathComponent("broken.m4a")
    try Data("x".utf8).write(to: broken)
    _ = try await call(server, "transcribe_file", ["path": broken.path])
    let lock = MCPExecutionLock.acquire(in: directory)
    XCTAssertNotNil(lock)
    lock.map(MCPExecutionLock.release)
  }

  func testLogHasToolDurationAndResultButNoPathOrText() async throws {
    let server = try makeServer()
    let file = try audioFile(name: "secret-talk.m4a")
    _ = try await call(server, "transcribe_file", ["path": file.path])
    enabled = false
    _ = try await call(server, "transcribe_file", ["path": file.path])
    let calls = logLines.filter { $0.hasPrefix("call ") }
    XCTAssertEqual(calls.count, 2)
    XCTAssertTrue(calls[0].contains("tool=transcribe_file") && calls[0].contains("result=ok"))
    XCTAssertTrue(calls[0].contains("ms="))
    XCTAssertTrue(calls[1].contains("result=disabled"))
    let all = logLines.joined(separator: "\n")
    XCTAssertFalse(all.contains("secret-talk"))
    XCTAssertFalse(all.contains(directory.path))
    XCTAssertFalse(all.contains("hello"))
  }

  func testWrongShapesAreRefusedAndNotAnswered() async throws {
    let server = try makeServer()
    var reply = try await send(
      server, ["jsonrpc": "2.0", "id": true, "method": "ping"])
    XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32600)
    XCTAssertTrue(reply?["id"] is NSNull)
    reply = try await send(server, ["jsonrpc": "2.0", "id": NSNull(), "method": "ping"])
    XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32600)
    reply = try await send(server, ["jsonrpc": "2.0", "id": ["a": 1], "method": "ping"])
    XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32600)
    reply = try await send(server, ["jsonrpc": "2.0", "id": 5, "method": "ping", "params": []])
    XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32602)
    XCTAssertEqual(reply?["id"] as? Int, 5)
    let list = try await send(
      server,
      [
        "jsonrpc": "2.0", "id": 6, "method": "tools/call",
        "params": ["name": "status", "arguments": []],
      ])
    XCTAssertEqual((list?["error"] as? [String: Any])?["code"] as? Int, -32602)
    let name = try await send(
      server, ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": 5]])
    XCTAssertEqual((name?["error"] as? [String: Any])?["code"] as? Int, -32602)
    reply = try await send(server, ["jsonrpc": "2.0", "id": 1.5, "method": "ping"])
    XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32600)
    reply = try await send(server, ["jsonrpc": "2.0", "id": "abc", "method": "ping"])
    XCTAssertEqual(reply?["id"] as? String, "abc")
    reply = try await send(server, ["jsonrpc": "2.0", "id": 0, "method": "ping"])
    XCTAssertEqual(reply?["id"] as? Int, 0)
    let notification = try await send(
      server, ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1]])
    XCTAssertNil(notification)
    let batch = await server.handle(line: #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)
    XCTAssertTrue(try XCTUnwrap(batch).contains("-32600"))
  }

  func testRefusedCallsAreInTheLogWithAFixedToolName() async throws {
    let server = try makeServer()
    _ = try await send(
      server, request("tools/call", ["name": "my-private-secret-tool"]))
    _ = try await send(server, request("tools/call", ["name": ""]))
    _ = try await send(server, request("tools/call", ["name": "status", "arguments": []]))
    _ = try await send(
      server, ["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": []])
    let calls = logLines.filter { $0.hasPrefix("call ") }
    XCTAssertEqual(calls.count, 4)
    XCTAssertTrue(calls[3].contains("tool=unknown") && calls[3].contains("result=invalid"))
    XCTAssertTrue(calls[0].contains("tool=unknown") && calls[0].contains("result=invalid"))
    XCTAssertTrue(calls[1].contains("tool=unknown") && calls[1].contains("result=invalid"))
    XCTAssertTrue(calls[2].contains("tool=status") && calls[2].contains("result=invalid"))
    XCTAssertFalse(logLines.joined().contains("secret"))
  }

  func testAModelErrorWithAPathDoesNotReachTheClient() async throws {
    let secret = "/Users/someone/Library/Application Support/Dict Local AI/Models/x.mlmodelc"
    let backend = MCPLiveBackend.make(
      directory: directory, hooks: try makeHooks(),
      makeRecognizer: { _ in
        throw NSError(
          domain: "Core ML", code: 3,
          userInfo: [NSLocalizedDescriptionKey: "Could not load \(secret)"])
      }, isEnabled: { true })
    let server = MCPServer(backend: backend, log: { _, _ in })
    let file = try audioFile()
    let result = try await call(server, "transcribe_file", ["path": file.path])
    XCTAssertEqual(result["isError"] as? Bool, true)
    XCTAssertTrue(text(of: result).contains("not ready"))
    XCTAssertFalse("\(result)".contains("Users"))
    XCTAssertFalse("\(result)".contains("mlmodelc"))
  }

  func testOnlyFixedMessagesPassSafeError() {
    let path = NSError(
      domain: NSCocoaErrorDomain, code: 260,
      userInfo: [NSLocalizedDescriptionKey: "The file /Users/a/secret.m4a does not exist"])
    let safe = MCPLiveBackend.safeError(path) as? MCPToolError
    XCTAssertEqual(safe?.message, "The file could not be read or recognized.")
    let own = MCPLiveBackend.safeError(AppFailure("audio.the-video-has-no-sound")) as? MCPToolError
    XCTAssertEqual(own?.code, .failed)
    XCTAssertFalse(own?.message.contains("/") ?? true)
    XCTAssertTrue(MCPLiveBackend.safeError(CancellationError()) is CancellationError)
    let wrapped = AppFailure(
      "recognition.nemotron-3-could-not-finish", "/Users/a/Library/Caches/model.mlmodelc")
    let hidden = MCPLiveBackend.safeError(wrapped) as? MCPToolError
    XCTAssertEqual(hidden?.message, "The file could not be read or recognized.")
    let missing = MCPLiveBackend.safeError(AppFailure("recognition.parakeet-is-not-ready"))
    XCTAssertEqual((missing as? MCPToolError)?.message, MCPLiveBackend.modelsNotReady)
  }

  func testLineSplitterDropsALongLineWithoutKeepingIt() {
    var splitter = MCPLineSplitter()
    let chunk = Data(repeating: 0x61, count: 300_000)
    var items: [MCPLineSplitter.Item] = []
    var biggest = 0
    for _ in 0..<10 {
      items += splitter.feed(chunk)
      biggest = max(biggest, splitter.bufferedCount)
    }
    XCTAssertEqual(items, [.tooLong])
    XCTAssertLessThanOrEqual(biggest, MCPLineSplitter.limit)
    XCTAssertEqual(splitter.bufferedCount, 0, "the rest of the long line is not kept")
    items = splitter.feed(Data("tail\n{\"a\":1}\n\nnext".utf8))
    XCTAssertEqual(items, [.line("{\"a\":1}")], "the tail of the long line is skipped")
    items = splitter.feed(Data("\n".utf8))
    XCTAssertEqual(items, [.line("next")])
  }

  private var gate: CheckedContinuation<Void, Never>?
  private var cancelledRun = false
  private var started = false

  private func slowServer(waitsForGate: Bool) -> MCPServer {
    let backend = MCPBackend(
      isEnabled: { true },
      status: { .init(version: "1", modelsReady: true, mcpEnabled: true) },
      transcribeFile: { [unowned self] _ in
        started = true
        do {
          if waitsForGate {
            await withCheckedContinuation { gate = $0 }
          } else {
            try await Task.sleep(for: .seconds(30))
          }
        } catch {
          cancelledRun = true
          throw error
        }
        return MCPTranscription(text: "done", duration: 1, segments: [], warnings: [])
      })
    return MCPServer(backend: backend, log: { [unowned self] in logLines.append("\($0) \($1)") })
  }

  private var written: [String] = []
  private var released = 0

  private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  private func line(_ message: [String: Any]) throws -> MCPLineSplitter.Item {
    .line(String(data: try JSONSerialization.data(withJSONObject: message), encoding: .utf8)!)
  }

  func testPingStatusAndABusyAnswerComeWhileAFileIsTranscribed() async throws {
    let server = slowServer(waitsForGate: true)
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(
        stream, write: { [unowned self] in written.append($0) },
        release: { [unowned self] in released += 1 })
    }
    let transcribe: [String: Any] = [
      "name": "transcribe_file", "arguments": ["path": "/tmp/a.m4a"],
    ]
    input.yield(try line(request("tools/call", transcribe, id: 1)))
    await waitUntil { gate != nil }
    input.yield(try line(request("ping", id: 2)))
    input.yield(try line(request("tools/call", ["name": "status"], id: 3)))
    input.yield(try line(request("tools/call", transcribe, id: 4)))
    await waitUntil { written.count >= 3 }
    XCTAssertEqual(written.count, 3, "the transcription has not answered yet: \(written)")
    XCTAssertTrue(written.contains { $0.contains(#""id":2"#) })
    XCTAssertTrue(written.contains { $0.contains(#""id":3"#) && $0.contains("models_ready") })
    XCTAssertTrue(written.contains { $0.contains(#""id":4"#) && $0.contains("busy") })
    XCTAssertFalse(written.contains { $0.contains(#""id":1"#) })
    gate?.resume()
    await waitUntil { written.count == 4 }
    input.finish()
    await serving.value
    XCTAssertEqual(written.count, 4)
    XCTAssertTrue(written.contains { $0.contains(#""id":1"#) && $0.contains("done") })
    XCTAssertEqual(released, 4, "every message gives its place back")
  }

  func testCancellationStopsTheRunAndSendsNoReply() async throws {
    let server = slowServer(waitsForGate: false)
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(
        stream, write: { [unowned self] in written.append($0) },
        release: { [unowned self] in released += 1 })
    }
    input.yield(
      try line(
        request(
          "tools/call",
          ["name": "transcribe_file", "arguments": ["path": "/tmp/a.m4a"]], id: 7)))
    await waitUntil { started }
    input.yield(
      try line(
        ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 7]]))
    input.finish()
    await serving.value
    XCTAssertTrue(cancelledRun, "the run saw the cancellation")
    XCTAssertTrue(written.isEmpty, "\(written)")
    XCTAssertTrue(logLines.contains { $0.contains("result=cancelled") })
    let again = slowServer(waitsForGate: true)
    let (second, secondInput) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    gate = nil
    written = []
    let serving2 = Task { @MainActor in
      await again.serve(
        second, write: { [unowned self] in written.append($0) }, release: {})
    }
    secondInput.yield(
      try line(
        request(
          "tools/call",
          ["name": "transcribe_file", "arguments": ["path": "/tmp/a.m4a"]], id: 8)))
    await waitUntil { gate != nil }
    secondInput.yield(
      try line(
        ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 99]]))
    gate?.resume()
    await waitUntil { written.count == 1 }
    secondInput.finish()
    await serving2.value
    XCTAssertEqual(written.count, 1)
    XCTAssertTrue(written[0].contains("done"))
  }

  func testATooLongLineIsAnsweredWithAParseError() async throws {
    let server = try makeServer()
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(
        stream, write: { [unowned self] in written.append($0) }, release: {})
    }
    input.yield(.tooLong)
    input.finish()
    await serving.value
    XCTAssertEqual(written.count, 1)
    XCTAssertTrue(written[0].contains("-32700"))
  }

  func testBrokenUTF8IsAParseErrorAndTheNextLineWorks() async throws {
    var splitter = MCPLineSplitter()
    XCTAssertEqual(splitter.feed(Data([0x7B, 0xFF, 0x7D, 0x0A])), [.badEncoding])
    let server = try makeServer()
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(stream, write: { [unowned self] in written.append($0) }, release: {})
    }
    input.yield(.badEncoding)
    input.yield(try line(request("ping", id: 2)))
    input.finish()
    await serving.value
    XCTAssertEqual(written.count, 2)
    XCTAssertTrue(written[0].contains("-32700"))
    XCTAssertTrue(written[1].contains(#""id":2"#))
  }

  func testFinishedMessagesLeaveNothingBehind() async throws {
    let server = try makeServer()
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(
        stream, write: { [unowned self] in written.append($0) },
        release: { [unowned self] in released += 1 })
    }
    for number in 0..<1000 { input.yield(try line(request("ping", id: number))) }
    input.finish()
    await serving.value
    XCTAssertEqual(written.count, 1000)
    XCTAssertEqual(released, 1000)
    XCTAssertEqual(server.trackedTaskCount, 0)
  }

  private func transcribeLine(_ path: String, id: Int) throws -> MCPLineSplitter.Item {
    try line(
      request("tools/call", ["name": "transcribe_file", "arguments": ["path": path]], id: id))
  }

  private func cancelLine(_ id: Int) throws -> MCPLineSplitter.Item {
    try line(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": id]])
  }

  func testACancellationAfterItsRequestStopsTheRunAndSendsNoReply() async throws {
    let server = slowServer(waitsForGate: false)
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(stream, write: { [unowned self] in written.append($0) }, release: {})
    }
    input.yield(try transcribeLine("/tmp/a.m4a", id: 3))
    input.yield(try cancelLine(3))
    await waitUntil { logLines.contains { $0.contains("result=cancelled") } }
    XCTAssertTrue(logLines.contains { $0.contains("result=cancelled") })
    XCTAssertTrue(cancelledRun)
    input.finish()
    await serving.value
    XCTAssertTrue(written.isEmpty, "\(written)")
  }

  func testACancelledRequestSendsNoReplyAndNoHook() async throws {
    let server = try makeServer()
    let file = try audioFile()
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(stream, write: { [unowned self] in written.append($0) }, release: {})
    }
    input.yield(try transcribeLine(file.path, id: 4))
    input.yield(try cancelLine(4))
    await waitUntil { logLines.contains { $0.contains("result=cancelled") } }
    XCTAssertTrue(logLines.contains { $0.contains("result=cancelled") }, "\(logLines)")
    input.finish()
    await serving.value
    XCTAssertTrue(written.isEmpty)
    XCTAssertTrue(hookRuns().isEmpty)
    assertLockFree()
  }

  func testClosingStdinCancelsARunningTranscription() async throws {
    let server = slowServer(waitsForGate: false)
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(stream, write: { [unowned self] in written.append($0) }, release: {})
    }
    input.yield(try transcribeLine("/tmp/a.m4a", id: 5))
    await waitUntil { started }
    let began = Date()
    input.finish()
    await serving.value
    XCTAssertLessThan(Date().timeIntervalSince(began), 5, "it did not wait for the 30 s run")
    XCTAssertTrue(cancelledRun)
    XCTAssertTrue(written.isEmpty)
    XCTAssertEqual(server.trackedTaskCount, 0)
  }

  func testClosingStdinDoesNotWaitLongerThanTheGraceForARunThatIgnoresTheCancel() async throws {
    let server = slowServer(waitsForGate: true)
    server.endGrace = .milliseconds(300)
    let (stream, input) = AsyncStream<MCPLineSplitter.Item>.makeStream()
    let serving = Task { @MainActor in
      await server.serve(stream, write: { [unowned self] in written.append($0) }, release: {})
    }
    input.yield(try transcribeLine("/tmp/a.m4a", id: 6))
    await waitUntil { gate != nil }
    let began = Date()
    input.finish()
    await serving.value
    XCTAssertLessThan(Date().timeIntervalSince(began), 3)
    XCTAssertEqual(server.trackedTaskCount, 1, "the run is still there; the process ends anyway")
    gate?.resume()
    await waitUntil { server.trackedTaskCount == 0 }
  }

  private func liveBackend(
    hooks: HookService, recognizer: @escaping RecognitionCommandRunner.FileRecognizerFactory
  ) -> MCPBackend {
    MCPLiveBackend.make(
      directory: directory, hooks: hooks, makeRecognizer: recognizer, isEnabled: { true })
  }

  private func hookRuns() -> [String] { hookLog.filter { $0.hasPrefix("[hooks] run") } }

  private func assertLockFree(file: StaticString = #filePath, line: UInt = #line) {
    let free = MCPExecutionLock.acquire(in: directory)
    XCTAssertNotNil(free, "the lock is free", file: file, line: line)
    free.map(MCPExecutionLock.release)
  }

  func testCancelDuringModelLoadSendsNoHookAndFreesTheLock() async throws {
    let backend = liveBackend(hooks: try makeHooks()) { _ in
      try await Task.sleep(for: .seconds(30))
      return FakeRecognizer(segments: [])
    }
    let file = try audioFile()
    let task = Task { @MainActor in try await backend.transcribeFile(file.path) }
    try await Task.sleep(for: .milliseconds(300))
    task.cancel()
    let result = await task.result
    XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertTrue(hookRuns().isEmpty)
    assertLockFree()
  }

  func testARecognizerThatAnswersAfterTheCancelSendsNoHook() async throws {
    var resume: CheckedContinuation<Void, Never>?
    let backend = liveBackend(hooks: try makeHooks()) { [segments] _ in
      await withCheckedContinuation { resume = $0 }
      return FakeRecognizer(segments: segments)
    }
    let file = try audioFile()
    let task = Task { @MainActor in try await backend.transcribeFile(file.path) }
    await waitUntil { resume != nil }
    task.cancel()
    resume?.resume()
    let result = await task.result
    XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertTrue(hookRuns().isEmpty, "\(hookLog)")
    assertLockFree()
  }

  func testCancelStopsARunningHookAndTheLockIsHeldUntilItStopped() async throws {
    let hooks = try makeHooks(body: "cat > /dev/null; sleep 30")
    var recognized = false
    let backend = liveBackend(hooks: hooks) { [segments] _ in
      recognized = true
      return FakeRecognizer(segments: segments)
    }
    let file = try audioFile()
    let task = Task { @MainActor in try await backend.transcribeFile(file.path) }
    await waitUntil { recognized }
    try await Task.sleep(for: .milliseconds(1500))
    XCTAssertNil(MCPExecutionLock.acquire(in: directory), "held while the hook runs")
    let began = Date()
    task.cancel()
    _ = await task.result
    XCTAssertLessThan(Date().timeIntervalSince(began), 10, "the hook was stopped, not waited for")
    XCTAssertFalse(hookRuns().contains { $0.contains("reason=none") }, "\(hookLog)")
    assertLockFree()
  }

  func testMCPIsOffByDefaultAndTheSwitchIsKept() throws {
    let folder = directory.appendingPathComponent("prefs")
    let first = JSONPreferences(directory: folder)
    XCTAssertFalse(first.mcpEnabled)
    XCTAssertFalse(PreferenceDefaults.mcpEnabled)
    first.mcpEnabled = true
    XCTAssertTrue(JSONPreferences(directory: folder).mcpEnabled)
    XCTAssertTrue(Preferences(storage: JSONPreferences(directory: folder)).mcpEnabled)
  }

  func testClientConfigNamesTheBinaryAndTheFlag() throws {
    let text = MCPClientConfig.json(
      executable: "/Applications/Dict Local AI.app/Contents/MacOS/DictLocalAI")
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    let server = try XCTUnwrap(
      (object["mcpServers"] as? [String: Any])?["dict-local-ai"] as? [String: Any])
    XCTAssertEqual(
      server["command"] as? String,
      "/Applications/Dict Local AI.app/Contents/MacOS/DictLocalAI")
    XCTAssertEqual(server["args"] as? [String], ["--mcp"])
  }

  func testArgumentsOfTheFlag() {
    XCTAssertTrue(MCPArguments.isRequested(["--mcp"]))
    XCTAssertFalse(MCPArguments.isRequested(["--check-localization"]))
    XCTAssertTrue(MCPArguments.isValid(["--mcp"]))
    XCTAssertFalse(MCPArguments.isValid(["--mcp", "--port", "1"]))
  }
}
