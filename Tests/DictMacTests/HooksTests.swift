import DictApplication
import DictCore
import Foundation
import XCTest

@testable import DictLocalAI

@MainActor
final class HooksTests: IsolatedTestCase {
  fileprivate var directory: URL!
  fileprivate var logLines: [String] = []
  fileprivate var switchOn = true {
    didSet { currentService?.switchChanged(to: switchOn) }
  }
  fileprivate var currentService: HookService?

  override func setUp() async throws {
    try await super.setUp()
    directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("dict-hooks-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    logLines = []
    switchOn = true
    currentService = nil
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
    try await super.tearDown()
  }

  fileprivate func script(_ body: String) throws -> String {
    let url = directory.appendingPathComponent("hook-\(UUID().uuidString).sh")
    try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url.path
  }

  fileprivate func writeConfiguration(_ hooks: [[String: Any]]) throws {
    let data = try JSONSerialization.data(withJSONObject: ["hooks": hooks])
    try data.write(to: directory.appendingPathComponent("hooks.json"))
  }

  fileprivate func makeService(
    _ hooks: [[String: Any]], enabled: Bool = true, limits: HookLimits = .standard,
    chainSeconds: Double = 2
  ) throws -> HookService {
    try writeConfiguration(hooks)
    switchOn = enabled
    let made = HookService(
      file: HookConfigurationFile(directory: directory), isEnabled: { [unowned self] in switchOn },
      limits: limits, chainSeconds: chainSeconds,
      log: { [unowned self] in logLines.append("[\($0)] \($1) \($2)") })
    currentService = made
    return made
  }

  fileprivate func hook(
    _ event: HookEvent, _ command: String, args: [String] = [], timeout: Double? = nil,
    network: Bool? = nil, enabled: Bool? = nil
  ) -> [String: Any] {
    var value: [String: Any] = ["event": event.rawValue, "command": command, "args": args]
    if let timeout { value["timeoutSeconds"] = timeout }
    if let network { value["network"] = network }
    if let enabled { value["enabled"] = enabled }
    return value
  }

  fileprivate func transcript(_ text: String = "hello world") -> FileTranscript {
    var value = FileTranscript(source: "Dictation", duration: 2.5)
    value.audioFile = "private-name.caf"
    value.segments = [
      TranscriptSegment(start: 0, end: 2, text: text, speakerID: "1", channel: "microphone")
    ]
    return value
  }

  fileprivate func transform(_ service: HookService, _ text: String = "hello world") async -> String
  {
    let deadline = service.newChainDeadline()
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    return await service.transform(
      text, transcript: transcript(text), plan: plan, deadline: deadline)
  }

  func testHookOutputReplacesTheTextAndTheTrailingNewlineIsDropped() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf 'REPLACED\\n\\n'"))
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "REPLACED")
  }

  func testHookGetsOneJSONWithTheExportAndNoAudioPath() async throws {
    let service = try makeService([hook(.dictationBeforeInsert, try script("cat"))])
    let echoed = await transform(service)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(echoed.utf8)) as? [String: Any])
    XCTAssertEqual(json["schemaVersion"] as? Int, 1)
    XCTAssertEqual(json["event"] as? String, "dictation.before_insert")
    XCTAssertEqual(json["mode"] as? String, "dictation")
    XCTAssertEqual(json["text"] as? String, "hello world")
    XCTAssertEqual(json["durationSeconds"] as? Double, 2.5)
    XCTAssertNotNil(
      ISO8601DateFormatter().date(from: try XCTUnwrap(json["time"] as? String)))
    let exported = try XCTUnwrap(json["transcript"] as? [String: Any])
    let segment = try XCTUnwrap((exported["segments"] as? [[String: Any]])?.first)
    XCTAssertEqual(segment["text"] as? String, "hello world")
    XCTAssertEqual(segment["speakerID"] as? String, "1")
    XCTAssertNil(exported["audioFile"])
    XCTAssertFalse(echoed.contains("private-name"))
  }

  func testHooksRunInFileOrderAndTheOutputOfOneIsTheInputOfTheNext() async throws {
    let first = try script("cat >/dev/null; printf 'one'")
    let second = try script(
      "sed -n 's/^.*\"schemaVersion\":1,\"text\":\"\\([^\"]*\\)\",\"time\".*$/\\1/p' | tr -d '\\n'; printf '!'"
    )
    let service = try makeService([
      hook(.dictationBeforeInsert, first), hook(.dictationBeforeInsert, second),
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "one!")
  }

  func testTimeoutKeepsTheOriginalTextAndStopsTheHook() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("sleep 20; printf 'late'"), timeout: 0.3)
    ])
    let started = Date()
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    XCTAssertEqual(service.rows.first?.failure, .timeout)
    XCTAssertTrue(logLines.contains { $0.contains("reason=timeout") })
  }

  func testNonZeroExitKeepsTheOriginalTextEvenWithOutput() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("printf 'REPLACED'; exit 3"))
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .exitCode)
    XCTAssertTrue(logLines.contains { $0.contains("exit=3") })
  }

  func testEmptyOrWhitespaceOutputKeepsTheOriginalText() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf ' \\n\\t\\n'"))
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .emptyOutput)
  }

  func testTooLargeOutputKeepsTheOriginalText() async throws {
    var limits = HookLimits.standard
    limits.outputBytes = 1000
    let service = try makeService(
      [hook(.dictationBeforeInsert, try script("head -c 5000 /dev/zero | tr '\\0' 'a'"))],
      limits: limits)
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .outputTooLarge)
  }

  func testOutputOfExactlyTheLimitIsAccepted() async throws {
    var limits = HookLimits.standard
    limits.outputBytes = 1000
    let service = try makeService(
      [hook(.dictationBeforeInsert, try script("head -c 1000 /dev/zero | tr '\\0' 'a'"))],
      limits: limits)
    let result = await transform(service)
    XCTAssertEqual(result.count, 1000)
  }

  func testOutputThatIsNotUTF8KeepsTheOriginalText() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("printf '\\377\\376'"))
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .invalidOutput)
  }

  func testAFailureLateInTheChainGivesBackTheOriginalNotTheEarlierOutput() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf 'one'")),
      hook(.dictationBeforeInsert, try script("exit 1")),
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
  }

  func testMissingCommandKeepsTheOriginalText() async throws {
    let service = try makeService([hook(.dictationBeforeInsert, "/nonexistent/hook")])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .commandUnavailable)
  }

  func testMemoryAboveTheLimitStopsTheHook() async throws {
    var limits = HookLimits.standard
    limits.memoryBytes = 40 * 1_048_576
    let service = try makeService(
      [
        hook(
          .dictationBeforeInsert,
          try script("exec /usr/bin/perl -e '$x = \"a\" x 200000000; sleep 10'"), timeout: 2)
      ], limits: limits)
    let started = Date()
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .memoryLimit)
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.9)
  }

  func testNothingRunsWhileTheSwitchIsOff() async throws {
    let service = try makeService(
      [hook(.dictationBeforeInsert, try script("printf 'REPLACED'"))], enabled: false)
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    XCTAssertTrue(plan.hooks.isEmpty)
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    await service.notify(.meetingSaved, transcript: transcript()).value
    XCTAssertTrue(logLines.isEmpty)
    await service.load()
    XCTAssertEqual(service.rows.count, 1)
  }

  func testDisabledHookDoesNotRun() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("printf 'REPLACED'"), enabled: false)
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertFalse(service.rows[0].enabled)
    XCTAssertTrue(logLines.isEmpty)
  }

  func testHookOfAnotherEventDoesNotRunForBeforeInsert() async throws {
    let service = try makeService([
      hook(.meetingSaved, try script("printf 'REPLACED'"))
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
  }

  func testInvalidJSONRunsNoHookAndShowsTheError() async throws {
    let service = try makeService([])
    try Data("{ not json".utf8).write(to: service.file.url)
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    XCTAssertTrue(plan.hooks.isEmpty)
    XCTAssertEqual(service.configurationError, .invalid)
    XCTAssertTrue(service.rows.isEmpty)
    XCTAssertTrue(logLines.contains { $0 == "[hooks] config_invalid reason=invalid" })
  }

  func testOneBadHookInvalidatesTheWholeFile() throws {
    let good = hook(.dictationInserted, "/usr/bin/true")
    let cases: [([String: Any], HookConfigurationError)] = [
      (hook(.dictationInserted, "relative/path"), .relativeCommand(index: 1)),
      (hook(.dictationBeforeInsert, "/usr/bin/true", timeout: 4.5), .timeoutOutOfRange(index: 1)),
      (hook(.meetingSaved, "/usr/bin/true", timeout: 31), .timeoutOutOfRange(index: 1)),
      (hook(.meetingSaved, "/usr/bin/true", timeout: 0), .timeoutOutOfRange(index: 1)),
      (["event": "dictation.unknown", "command": "/usr/bin/true"], .invalid),
    ]
    for (bad, expected) in cases {
      try writeConfiguration([good, bad])
      let result = HookConfigurationFile(directory: directory).load()
      XCTAssertEqual(result.failureValue, expected, "\(bad)")
    }
  }

  func testDefaultsAndLimitsOfTheEvents() throws {
    try writeConfiguration([
      ["event": "dictation.before_insert", "command": "/usr/bin/true"],
      ["event": "file.transcribed", "command": "/usr/bin/true", "timeoutSeconds": 30],
    ])
    let loaded = try HookConfigurationFile(directory: directory).load().get()
    XCTAssertEqual(loaded[0].timeoutSeconds, 4)
    XCTAssertEqual(loaded[1].timeoutSeconds, 30)
    XCTAssertFalse(loaded[0].network)
    XCTAssertTrue(loaded[0].enabled)
    XCTAssertEqual(loaded[0].args, [])
    XCTAssertEqual(HookEvent.allCases.map(\.maximumTimeoutSeconds), [4, 30, 30, 30])
  }

  func testMissingFileMeansNoHooksAndTheOpenButtonCreatesAnEmptyList() throws {
    let service = HookService(
      file: HookConfigurationFile(directory: directory), isEnabled: { true }, log: { _, _, _ in })
    XCTAssertEqual(try service.file.load().get(), [])
    let url = try service.prepareFile()
    XCTAssertEqual(url.lastPathComponent, "hooks.json")
    XCTAssertEqual(try service.file.load().get(), [])
    XCTAssertNil(service.configurationError)
    let before = try Data(contentsOf: url)
    _ = try service.prepareFile()
    XCTAssertEqual(try Data(contentsOf: url), before)
  }

  func testTheFileLivesInTheDataFolderThatDictDataDirMoves() {
    let moved = Paths.data(environment: ["DICT_DATA_DIR": directory.path])
    XCTAssertEqual(
      HookConfigurationFile(directory: moved).url.standardizedFileURL.path,
      directory.appendingPathComponent("hooks.json").standardizedFileURL.path)
  }

  func testTheSwitchIsOffByDefault() {
    XCTAssertFalse(PreferenceDefaults.hooksEnabled)
    let storage = JSONPreferences(directory: directory)
    XCTAssertFalse(storage.hooksEnabled)
    storage.hooksEnabled = true
    XCTAssertTrue(JSONPreferences(directory: directory).hooksEnabled)
  }

  func testNotificationHookGetsTheEventAndItsResultIsLoggedWithoutText() async throws {
    let command = try script(
      "grep -q '\"event\":\"meeting.saved\"' || exit 3; grep -q . ; printf 'ignored output'")
    let service = try makeService([hook(.meetingSaved, command, args: ["secret-argument"])])
    await service.notify(.meetingSaved, transcript: transcript("private words")).value
    let line = try XCTUnwrap(logLines.first { $0.hasPrefix("[hooks] run") })
    XCTAssertTrue(line.contains("event=meeting.saved index=0 exit=0"), line)
    XCTAssertTrue(line.contains("bytes=14 reason=none"), line)
    for line in logLines {
      XCTAssertFalse(line.contains("private words"))
      XCTAssertFalse(line.contains("secret-argument"))
      XCTAssertFalse(line.contains(command))
    }
    XCTAssertNil(service.rows[0].failure)
  }

  func testNotificationReturnsBeforeASlowHookEnds() async throws {
    let service = try makeService([hook(.fileTranscribed, try script("sleep 1"))])
    let started = Date()
    let task = service.notify(.fileTranscribed, transcript: transcript())
    XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    await task.value
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 1)
  }

  func testNotificationsRunOneAfterAnotherInOrder() async throws {
    let service = try makeService([
      hook(.meetingSaved, try script("sleep 0.3")), hook(.meetingSaved, try script("exit 0")),
    ])
    let first = service.notify(.meetingSaved, transcript: transcript())
    let second = service.notify(.meetingSaved, transcript: transcript())
    await first.value
    XCTAssertEqual(logLines.count, 2)
    await second.value
    XCTAssertEqual(
      logLines.compactMap { $0.split(separator: " ").first(where: { $0.hasPrefix("index=") }) },
      ["index=0", "index=1", "index=0", "index=1"])
  }

  func testAFailingNotificationHookIsShownAndLaterRunsClearIt() async throws {
    let flag = directory.appendingPathComponent("flag")
    let service = try makeService([
      hook(.meetingSaved, try script("test -e \"$1\" || exit 1"), args: [flag.path])
    ])
    await service.notify(.meetingSaved, transcript: transcript()).value
    XCTAssertEqual(service.rows[0].failure, .exitCode)
    FileManager.default.createFile(atPath: flag.path, contents: Data())
    await service.notify(.meetingSaved, transcript: transcript()).value
    XCTAssertNil(service.rows[0].failure)
  }

  func testNotificationTextCanBeTheInsertedText() async throws {
    let command = try script("grep -q '\"text\":\"inserted text\"' || exit 4")
    let service = try makeService([hook(.dictationInserted, command)])
    await service.notify(
      .dictationInserted, transcript: transcript("recognized"), text: "inserted text"
    )
    .value
    XCTAssertNil(service.rows[0].failure)
  }

  private func listener() throws -> (port: UInt16, close: () -> Void) {
    let socketFD = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(socketFD, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(bound, 0)
    XCTAssertEqual(Darwin.listen(socketFD, 8), 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
    }
    return (UInt16(bigEndian: address.sin_port), { Darwin.close(socketFD) })
  }

  func testNetworkFalseBlocksAConnectionThatNetworkTrueAllows() async throws {
    let server = try listener()
    defer { server.close() }
    let command = try script("/usr/bin/nc -z -w 2 127.0.0.1 \"$1\" >/dev/null 2>&1; printf '%s' $?")
    let service = try makeService([
      hook(.dictationBeforeInsert, command, args: ["\(server.port)"], timeout: 2, network: true)
    ])
    let allowed = await transform(service)
    XCTAssertEqual(allowed, "0", "control: the listener must be reachable when network is on")
    let blocked = try makeService([
      hook(.dictationBeforeInsert, command, args: ["\(server.port)"], timeout: 2)
    ])
    let denied = await transform(blocked)
    XCTAssertNotEqual(denied, "0")
    XCTAssertNotEqual(denied, "hello world", "the hook ran and printed the exit code of nc")
  }

  func testWritesWorkOnlyInTheTemporaryWorkFolder() async throws {
    let outside = directory.appendingPathComponent("escape.txt")
    let command = try script(
      #"echo x > "$1" 2>/dev/null; outside=$?; err=$( { echo y > inside.txt; } 2>&1 ); inside=$?; printf '%s %s %s %s' "$outside" "$inside" "$(pwd -P)" "$err""#
    )
    let service = try makeService([hook(.dictationBeforeInsert, command, args: [outside.path])])
    let result = await transform(service)
    let parts = result.split(separator: " ", maxSplits: 3).map(String.init)
    XCTAssertEqual(Array(parts.prefix(2)), ["1", "0"], result)
    XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
    let work = parts[2]
    XCTAssertTrue(work.contains("dict-hook-"), result)
    XCTAssertFalse(FileManager.default.fileExists(atPath: work), "the work folder is removed")
  }

  func testEnvironmentHasOnlyPathHomeAndLangAndNoAppVariables() async throws {
    XCTAssertNotNil(ProcessInfo.processInfo.environment["DICT_DATA_DIR"], "test setup")
    let command = try script(
      "/usr/bin/env | /usr/bin/cut -d= -f1 | /usr/bin/sort | /usr/bin/tr '\\n' ' '")
    let service = try makeService([hook(.dictationBeforeInsert, command)])
    let names = await transform(service)
    XCTAssertFalse(names.contains("DICT_"), names)
    for name in ["PATH", "HOME", "LANG"] { XCTAssertTrue(names.contains(name), names) }
  }

  func testArgumentsAreNotReadByAShell() async throws {
    let command = try script("printf '%s|%s' \"$1\" \"$2\"")
    let service = try makeService([
      hook(.dictationBeforeInsert, command, args: ["a b; echo injected", "$HOME `id`"])
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "a b; echo injected|$HOME `id`")
  }

  func testProcessesTheHookLeftBehindAreKilledWithItsGroup() async throws {
    let command = try script("sleep 37 </dev/null >/dev/null 2>&1 &\nprintf '%s' $!")
    let service = try makeService([hook(.dictationBeforeInsert, command)])
    let output = await transform(service)
    let child = try XCTUnwrap(pid_t(output))
    var alive = true
    for _ in 0..<50 where alive {
      alive = kill(child, 0) == 0
      if alive { try await Task.sleep(for: .milliseconds(20)) }
    }
    XCTAssertFalse(alive, "the background child of the hook must be gone")
  }

  func testTheFileSizeLimitStopsALargeWrite() async throws {
    var limits = HookLimits.standard
    limits.fileBlocks = 8
    let command = try script("head -c 100000 /dev/zero > big.bin 2>/dev/null; printf 'done %s' $?")
    let service = try makeService([hook(.dictationBeforeInsert, command)], limits: limits)
    let result = await transform(service)
    XCTAssertNotEqual(result, "done 0")
  }
}

extension HooksTests {

  func testHookThatNeverStopsWritingIsStoppedByTheSizeLimitInTime() async throws {
    let service = try makeService([hook(.dictationBeforeInsert, try script("exec yes"))])
    let started = Date()
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.9)
    XCTAssertEqual(service.rows.first?.failure, .outputTooLarge)
  }

  func testHookThatNeverStopsWritingIsStoppedByTheDeadlineWhenSizeIsNotLimited() async throws {
    var limits = HookLimits.standard
    limits.outputBytes = Int.max / 2
    let service = try makeService(
      [hook(.dictationBeforeInsert, try script("exec yes"), timeout: 0.5)], limits: limits)
    let started = Date()
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.9)
    XCTAssertEqual(service.rows.first?.failure, .timeout)
  }

  func testNotificationHookThatNeverStopsWritingDoesNotHoldTheQueue() async throws {
    let service = try makeService([
      hook(.meetingSaved, try script("exec yes"), timeout: 0.5),
      hook(.meetingSaved, try script("exit 0")),
    ])
    let started = Date()
    await service.notify(.meetingSaved, transcript: transcript()).value
    XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    XCTAssertEqual(logLines.filter { $0.contains("reason=timeout") }.count, 1)
    XCTAssertEqual(logLines.filter { $0.contains("reason=none") }.count, 1)
  }

  func testSwitchingHooksOffStopsNotificationsThatAreAlreadyQueued() async throws {
    let service = try makeService([hook(.meetingSaved, try script("sleep 0.6"))])
    let first = service.notify(.meetingSaved, transcript: transcript())
    let second = service.notify(.meetingSaved, transcript: transcript())
    try await Task.sleep(for: .milliseconds(250))
    switchOn = false
    await first.value
    await second.value
    XCTAssertEqual(logLines.filter { $0.hasPrefix("[hooks] run") }.count, 1)
  }

  func testEditingTheFileStopsQueuedRunsAndOldResultsDoNotLandOnTheNewHook() async throws {
    let slowFailure = try script("sleep 0.6; exit 1")
    let service = try makeService([hook(.meetingSaved, slowFailure)])
    let first = service.notify(.meetingSaved, transcript: transcript())
    let second = service.notify(.meetingSaved, transcript: transcript())
    try await Task.sleep(for: .milliseconds(250))
    try writeConfiguration([hook(.meetingSaved, try script("exit 0"), timeout: 5)])
    await service.load()
    await first.value
    await second.value
    let runs = logLines.filter { $0.hasPrefix("[hooks] run") }
    XCTAssertEqual(runs.count, 2)
    XCTAssertTrue(runs[0].contains("reason=exit_code"), "the old hook finished first")
    XCTAssertTrue(runs[1].contains("reason=none"), "the queued run used the new file")
    XCTAssertNil(service.rows[0].failure, "the exit code of the old hook is not the new hook's")
  }

  func testBadConfigurationAfterThePlanStopsTheChain() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; sleep 0.4; printf 'one'")),
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf 'two'")),
    ])
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    let running = Task {
      await service.transform(
        "hello world", transcript: transcript(), plan: plan, deadline: service.newChainDeadline())
    }
    try await Task.sleep(for: .milliseconds(150))
    try Data("{ broken".utf8).write(to: service.file.url)
    let result = await running.value
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(logLines.filter { $0.hasPrefix("[hooks] run") }.count, 1)
  }

  func testTheWholeChainSharesOneBudget() async throws {
    let slow = try script("cat >/dev/null; sleep 0.4; printf 'x'")
    let service = try makeService(
      Array(repeating: hook(.dictationBeforeInsert, slow, timeout: 2), count: 4), chainSeconds: 0.9)
    let started = Date()
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.6)
    let failures = service.rows.compactMap(\.failure)
    XCTAssertEqual(failures.count, 1)
    XCTAssertTrue([.chainTimeout, .timeout].contains(failures[0]), "\(failures)")
    XCTAssertTrue((2...3).contains(logLines.filter { $0.hasPrefix("[hooks] run") }.count))
  }

  func testCancellingTheChainStopsTheRunningHookAndKeepsTheOriginalText() async throws {
    let service = try makeService([hook(.dictationBeforeInsert, try script("sleep 20"), timeout: 2)]
    )
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    let running = Task {
      await service.transform(
        "hello world", transcript: transcript(), plan: plan, deadline: service.newChainDeadline())
    }
    try await Task.sleep(for: .milliseconds(200))
    let started = Date()
    running.cancel()
    let result = await running.value
    XCTAssertEqual(result, "hello world")
    XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    XCTAssertNil(service.rows[0].failure, "a cancel is not a failure of the hook")
    XCTAssertTrue(logLines.contains { $0.contains("reason=cancelled") })
  }

  func testMemoryOfAChildTheHookWaitsForCountsToo() async throws {
    var limits = HookLimits.standard
    limits.memoryBytes = 40 * 1_048_576
    let command = try script(
      #"/usr/bin/perl -e '$x = "a" x 200000000; sleep 10' & wait"#)
    let service = try makeService(
      [hook(.dictationBeforeInsert, command, timeout: 2)], limits: limits)
    let started = Date()
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .memoryLimit)
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.9)
  }

  private func processExists(matching marker: String) throws -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-f", marker]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus == 0
  }

  func testChildThatStartedANewSessionIsKilledWithTheHook() async throws {
    let marker = "dict-hook-marker-\(UUID().uuidString)"
    let command = try script(
      "/usr/bin/perl -MPOSIX -e 'POSIX::setsid(); sleep 40' \(marker) & wait")
    let service = try makeService([hook(.dictationBeforeInsert, command, timeout: 0.7)])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .timeout)
    var alive = true
    for _ in 0..<50 where alive {
      alive = try processExists(matching: marker)
      if alive { try await Task.sleep(for: .milliseconds(20)) }
    }
    XCTAssertFalse(alive, "a child in its own session must be gone")
  }

  func testSymlinkInTheWorkFolderCannotWriteOutside() async throws {
    let target = directory.appendingPathComponent("outside-target.txt")
    try Data("original".utf8).write(to: target)
    let command = try script(
      #"ln -s "$1" link 2>/dev/null; echo changed > link 2>/dev/null; printf '%s' $?"#)
    let service = try makeService([hook(.dictationBeforeInsert, command, args: [target.path])])
    let result = await transform(service)
    XCTAssertEqual(result, "1")
    XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
  }

  func testCommandIsNotStartedWhenALimitCannotBeSet() async throws {
    var limits = HookLimits.standard
    limits.fileBlocks = -1
    let service = try makeService(
      [hook(.dictationBeforeInsert, try script("printf 'REPLACED'"))], limits: limits)
    let result = await transform(service)
    XCTAssertEqual(result, "hello world", "the command did not run")
    XCTAssertEqual(service.rows.first?.failure, .limitsFailed)
  }

  func testTooManyQueuedNotificationsAreDroppedAndLogged() async throws {
    let service = try makeService([hook(.fileTranscribed, try script("sleep 0.15"))])
    var tasks: [Task<Void, Never>] = []
    for _ in 0..<(HookService.maximumQueuedNotifications + 2) {
      tasks.append(service.notify(.fileTranscribed, transcript: transcript()))
    }
    for task in tasks { await task.value }
    XCTAssertEqual(logLines.filter { $0 == "[hooks] dropped event=file.transcribed" }.count, 2)
    XCTAssertEqual(
      logLines.filter { $0.hasPrefix("[hooks] run") }.count, HookService.maximumQueuedNotifications)
  }

  func testSwitchOffReadsNoFileAndLogsNothing() async throws {
    let service = try makeService([], enabled: false)
    try Data("{ broken".utf8).write(to: service.file.url)
    await service.notify(.meetingSaved, transcript: transcript()).value
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    XCTAssertTrue(plan.hooks.isEmpty)
    XCTAssertNil(service.configurationError)
    XCTAssertTrue(logLines.isEmpty)
  }

  func testHugeConfigurationFileIsRefused() throws {
    let service = try makeService([])
    try Data(repeating: 0x20, count: HookConfigurationFile.maximumBytes + 1)
      .write(to: service.file.url)
    XCTAssertEqual(service.file.load().failureValue, .invalid)
  }
}

extension HooksTests {

  private func definition(_ command: String, timeout: Double = 5) -> HookDefinition {
    HookDefinition(event: .dictationBeforeInsert, command: command, timeoutSeconds: timeout)
  }

  private func nanoseconds(after seconds: Double) -> UInt64 {
    DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9)
  }

  func testStartThatIsNoLongerAllowedStartsNoProcessAndSendsNoText() throws {
    let command = try script("cat >/dev/null; printf 'REPLACED'")
    var asked = 0
    let result = HookProcessRunner.run(
      definition(command), input: Data("secret".utf8), captureOutput: true,
      startGuard: { _ in
        asked += 1
        return nil
      })
    XCTAssertEqual(asked, 1)
    XCTAssertEqual(result.failure, .cancelled)
    XCTAssertNil(result.exitCode, "no process ran")
    XCTAssertNil(result.output)
  }

  func testAlreadyCancelledRunEndsBeforeTheStart() throws {
    let command = try script("printf 'REPLACED'")
    var asked = 0
    let result = HookProcessRunner.run(
      definition(command), input: Data(), captureOutput: true, cancelled: { true },
      startGuard: { start in
        asked += 1
        return start()
      })
    XCTAssertEqual(asked, 0)
    XCTAssertEqual(result.failure, .cancelled)
  }

  func testSwitchedOffOrCancelledBeforeTheRunStartsNothing() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf 'REPLACED'"))
    ])
    let deadline = service.newChainDeadline()
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    switchOn = false
    var result = await service.transform(
      "hello world", transcript: transcript(), plan: plan, deadline: deadline)
    XCTAssertEqual(result, "hello world")
    switchOn = true
    let cancelled = Task {
      await service.transform(
        "hello world", transcript: transcript(), plan: plan, deadline: deadline)
    }
    cancelled.cancel()
    result = await cancelled.value
    XCTAssertEqual(result, "hello world")
    XCTAssertTrue(logLines.filter { $0.hasPrefix("[hooks] run") }.isEmpty, "nothing was started")
  }

  func testDeadlineThatPassedBeforeTheRunIsAChainTimeout() throws {
    let command = try script("printf 'REPLACED'")
    let result = HookProcessRunner.run(
      definition(command), input: Data(), captureOutput: true,
      deadline: DispatchTime.now().uptimeNanoseconds - 1)
    XCTAssertEqual(result.failure, .chainTimeout)
    XCTAssertNil(result.exitCode)
  }

  func testOutputOfAHookThatEndsAtTheDeadlineIsNeverAccepted() throws {
    let command = try script("sleep 0.3; printf 'late'")
    for _ in 0..<4 {
      let result = HookProcessRunner.run(
        definition(command), input: Data(), captureOutput: true, deadline: nanoseconds(after: 0.3))
      if result.failure == nil {
        XCTAssertLessThan(result.seconds, 0.3, "accepted after the deadline")
        XCTAssertNotNil(result.output)
      } else {
        XCTAssertEqual(result.failure, .chainTimeout)
        XCTAssertNil(result.output)
      }
    }
  }

  func testOwnTimeoutIsATimeoutAndTheChainDeadlineIsAChainTimeout() throws {
    let command = try script("sleep 5")
    let own = HookProcessRunner.run(
      definition(command, timeout: 0.3), input: Data(), captureOutput: true,
      deadline: nanoseconds(after: 3))
    XCTAssertEqual(own.failure, .timeout)
    let chain = HookProcessRunner.run(
      definition(command, timeout: 3), input: Data(), captureOutput: true,
      deadline: nanoseconds(after: 0.3))
    XCTAssertEqual(chain.failure, .chainTimeout)
  }

  func testTimeThatPassedBeforeTheChainReachedAHookIsCountedFromTheStart() async throws {
    let service = try makeService(
      [hook(.dictationBeforeInsert, try script("printf 'REPLACED'"))], chainSeconds: 0.3)
    let deadline = service.newChainDeadline()
    try await Task.sleep(for: .milliseconds(450))
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    let result = await service.transform(
      "hello world", transcript: transcript(), plan: plan, deadline: deadline)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .chainTimeout)
  }

  func testEventsWithoutHooksDoNotTakePlacesInTheQueue() async throws {
    let service = try makeService([
      hook(.meetingSaved, try script("sleep 0.5")),
      hook(.dictationInserted, try script("exit 0")),
    ])
    await service.load()
    let slow = service.notify(.meetingSaved, transcript: transcript())
    var others: [Task<Void, Never>] = []
    for _ in 0..<(HookService.maximumQueuedNotifications + 4) {
      others.append(service.notify(.fileTranscribed, transcript: transcript()))
    }
    let wanted = service.notify(.dictationInserted, transcript: transcript())
    for task in others + [slow, wanted] { await task.value }
    XCTAssertFalse(logLines.contains { $0.hasPrefix("[hooks] dropped") })
    XCTAssertEqual(logLines.filter { $0.contains("event=dictation.inserted") }.count, 1)
    XCTAssertEqual(logLines.filter { $0.contains("event=meeting.saved") }.count, 1)
  }

  func testChangedFileIsReadBeforeAnEventIsDropped() async throws {
    let service = try makeService([])
    await service.load()
    try writeConfiguration([hook(.fileTranscribed, try script("exit 0"))])
    await service.notify(.fileTranscribed, transcript: transcript()).value
    XCTAssertEqual(logLines.filter { $0.hasPrefix("[hooks] run") }.count, 1)
  }

  func testConfigurationThatIsNotARegularFileIsRefused() throws {
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("hooks.json"), withIntermediateDirectories: true)
    XCTAssertEqual(
      HookConfigurationFile(directory: directory).load().failureValue, .unreadable)
  }

  func testConfigurationIsReadOnlyUpToItsLimit() throws {
    let padding = String(repeating: " ", count: HookConfigurationFile.maximumBytes - 20)
    try Data(("{\"hooks\": []" + padding + "}").utf8)
      .write(to: directory.appendingPathComponent("hooks.json"))
    XCTAssertEqual(try HookConfigurationFile(directory: directory).load().get(), [])
    try Data(("{\"hooks\": []" + padding + "          }").utf8)
      .write(to: directory.appendingPathComponent("hooks.json"))
    XCTAssertEqual(HookConfigurationFile(directory: directory).load().failureValue, .invalid)
  }

  func testExitCode197IsAnOrdinaryExitCodeOfTheHook() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf 'REPLACED'; exit 197"))
    ])
    let result = await transform(service)
    XCTAssertEqual(result, "hello world")
    XCTAssertEqual(service.rows.first?.failure, .exitCode)
    XCTAssertTrue(logLines.contains { $0.contains("exit=197") && $0.contains("reason=exit_code") })
  }

  func testLimitStatusChannelIsNotLeftOpenForTheCommand() async throws {
    let command = try script(
      #"if (printf x >&3) 2>/dev/null; then printf open; else printf closed; fi"#)
    let service = try makeService([hook(.dictationBeforeInsert, command)])
    let result = await transform(service)
    XCTAssertEqual(result, "closed")
  }

  func testMembersKeepTheirIdentityAndASignalNeedsTheSameProcess() throws {
    let own = getpid()
    let members = HookProcessRunner.tree(root: own)
    let me = try XCTUnwrap(members.first { $0.pid == own })
    XCTAssertTrue(HookProcessRunner.isSame(me))
    let wrongStart = HookProcessRunner.Member(
      pid: me.pid, started: me.started + 1, parent: me.parent, group: me.group)
    XCTAssertFalse(HookProcessRunner.isSame(wrongStart))
    XCTAssertTrue(HookProcessRunner.tree(root: 0x3fff_fff0).isEmpty, "no such process")
  }

  func testSignalGoesOnlyToTheRecordedProcess() throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try child.run()
    defer {
      kill(child.processIdentifier, SIGKILL)
      child.waitUntilExit()
    }
    let member = try XCTUnwrap(
      HookProcessRunner.tree(root: child.processIdentifier).first {
        $0.pid == child.processIdentifier
      })
    let other = HookProcessRunner.Member(
      pid: member.pid, started: member.started + 1, parent: member.parent, group: member.group)
    XCTAssertFalse(HookProcessRunner.signalIfSame(other))
    XCTAssertTrue(child.isRunning, "a process with another start time is left alone")
    XCTAssertTrue(HookProcessRunner.signalIfSame(member))
    child.waitUntilExit()
    XCTAssertEqual(child.terminationStatus, SIGKILL)
  }

  private final class Switch: ObservableObject {
    @Published var hooksEnabled = true
  }

  func testSwitchThroughTheRealSubscriptionGivesTheNewValueToTheLock() throws {
    let service = try makeService([hook(.meetingSaved, try script("exit 0"))])
    let preferences = Switch()
    let subscription = service.follow(preferences.$hooksEnabled.dropFirst())
    preferences.hooksEnabled = false
    XCTAssertFalse(service.isOn, "the lock holds the new value, not the one before the change")
    preferences.hooksEnabled = true
    XCTAssertTrue(service.isOn)
    withExtendedLifetime(subscription) {}
  }

  func testSwitchedOffAfterThePlanThroughTheSubscriptionStartsNothing() async throws {
    let marker = directory.appendingPathComponent("started-\(UUID().uuidString)")
    let service = try makeService([
      hook(
        .dictationBeforeInsert, try script("touch '\(marker.path)'; cat >/dev/null; printf 'X'"))
    ])
    let preferences = Switch()
    let subscription = service.follow(preferences.$hooksEnabled.dropFirst())
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    preferences.hooksEnabled = false
    let result = await service.transform(
      "hello world", transcript: transcript(), plan: plan, deadline: service.newChainDeadline())
    XCTAssertEqual(result, "hello world")
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "no process was started")
    withExtendedLifetime(subscription) {}
  }

  func testFileReplacedAfterThePlanIsNotRunEvenWithTheSameContent() async throws {
    let marker = directory.appendingPathComponent("started-\(UUID().uuidString)")
    let command = try script("touch '\(marker.path)'; cat >/dev/null; printf 'X'")
    let service = try makeService([hook(.dictationBeforeInsert, command)])
    let plan = await service.activeHooks(for: .dictationBeforeInsert)
    XCTAssertNotNil(plan.fingerprint)
    try await Task.sleep(for: .milliseconds(20))
    try writeConfiguration([hook(.dictationBeforeInsert, command)])
    let result = await service.transform(
      "hello world", transcript: transcript(), plan: plan, deadline: service.newChainDeadline())
    XCTAssertEqual(result, "hello world")
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "no process was started")
    let fresh = await service.activeHooks(for: .dictationBeforeInsert)
    let again = await service.transform(
      "hello world", transcript: transcript(), plan: fresh, deadline: service.newChainDeadline())
    XCTAssertEqual(again, "X", "the next event reads the file again and runs")
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
      lock.lock()
      defer { lock.unlock() }
      value += 1
      return value
    }
  }

  func testCancelThatComesDuringTheStartIsSeenBeforeAnythingIsWritten() throws {
    let marker = directory.appendingPathComponent("input-\(UUID().uuidString)")
    let command = try script("cat > '\(marker.path)'")
    let counter = Counter()
    let result = HookProcessRunner.run(
      definition(command), input: Data("secret text".utf8), captureOutput: false,
      cancelled: { counter.next() > 2 })
    XCTAssertEqual(result.failure, .cancelled)
    let written = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
    XCTAssertEqual(written, "", "the hook got no text")
  }

  func testDeadlineThatPassesDuringTheStartStopsBeforeTheProcessStarts() throws {
    let marker = directory.appendingPathComponent("started-\(UUID().uuidString)")
    let command = try script("touch '\(marker.path)'")
    let result = HookProcessRunner.run(
      definition(command), input: Data(), captureOutput: false, deadline: nanoseconds(after: 0.15),
      startGuard: { start in
        usleep(300_000)
        return start()
      })
    XCTAssertEqual(result.failure, .chainTimeout)
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "no process was started")
  }

  func testSlowReadOfTheFileDoesNotHoldTheInsertionPastTheDeadline() async throws {
    try writeConfiguration([hook(.dictationBeforeInsert, try script("printf 'X'"))])
    switchOn = true
    let made = HookService(
      file: HookConfigurationFile(directory: directory), isEnabled: { true }, chainSeconds: 0.4,
      log: { [unowned self] in logLines.append("[\($0)] \($1) \($2)") },
      read: {
        Thread.sleep(forTimeInterval: 2.5)
        return HookConfigurationFile.Loaded(result: .success([]), fingerprint: nil)
      })
    let started = DispatchTime.now().uptimeNanoseconds
    let answer = await made.beforeInsert("hello world", transcript: transcript())
    let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
    XCTAssertNil(answer, "the recognized text stays")
    XCTAssertLessThan(seconds, 1.2, "2.5 s of reading did not delay the answer")
    XCTAssertTrue(logLines.contains { $0.hasPrefix("[hooks] chain_timeout") }, "\(logLines)")
  }

  func testNotificationCancelledWhileTheFileIsReadStartsNoProcess() async throws {
    try writeConfiguration([hook(.fileTranscribed, try script("exit 0"))])
    switchOn = true
    let release = DispatchSemaphore(value: 0)
    let file = HookConfigurationFile(directory: directory)
    let made = HookService(
      file: file, isEnabled: { true },
      log: { [unowned self] in logLines.append("[\($0)] \($1) \($2)") },
      read: {
        release.wait()
        return file.read()
      })
    let event = made.notify(.fileTranscribed, transcript: transcript())
    try await Task.sleep(for: .milliseconds(300))
    event.cancel()
    release.signal()
    await event.value
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue(logLines.filter { $0.hasPrefix("[hooks] run") }.isEmpty, "\(logLines)")
  }

  func testCancelledInsertionAnswersAtOnceWithoutHoldingTheCaller() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; sleep 1.5; printf 'X'"))
    ])
    let running = Task { await service.beforeInsert("hello world", transcript: transcript()) }
    try await Task.sleep(for: .milliseconds(300))
    let started = DispatchTime.now().uptimeNanoseconds
    running.cancel()
    let answer = await running.value
    XCTAssertNil(answer)
    XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9, 0.6)
  }

  func testBeforeInsertGivesTheReplacementAndNilWhenNothingChanged() async throws {
    let service = try makeService([
      hook(.dictationBeforeInsert, try script("cat >/dev/null; printf 'REPLACED'"))
    ])
    let replaced = await service.beforeInsert("hello world", transcript: transcript())
    XCTAssertEqual(replaced, "REPLACED")
    let none = try makeService([hook(.dictationBeforeInsert, try script("cat; exit 1"))])
    let kept = await none.beforeInsert("hello world", transcript: transcript())
    XCTAssertNil(kept)
  }

  func testColdStartDoesNotLetEventsWithoutHooksTakeTheQueue() async throws {
    let service = try makeService([
      hook(.meetingSaved, try script("sleep 0.4")), hook(.dictationInserted, try script("exit 0")),
    ])
    var tasks: [Task<Void, Never>] = []
    tasks.append(service.notify(.meetingSaved, transcript: transcript()))
    for _ in 0..<(HookService.maximumQueuedNotifications + 4) {
      tasks.append(service.notify(.fileTranscribed, transcript: transcript()))
    }
    tasks.append(service.notify(.dictationInserted, transcript: transcript()))
    for task in tasks { await task.value }
    XCTAssertFalse(logLines.contains { $0.hasPrefix("[hooks] dropped") }, "\(logLines)")
    XCTAssertEqual(logLines.filter { $0.contains("event=dictation.inserted") }.count, 1)
    XCTAssertEqual(logLines.filter { $0.contains("event=meeting.saved") }.count, 1)
  }

  func testReplacedFileDoesNotLetEventsWithoutHooksTakeTheQueue() async throws {
    let service = try makeService([])
    await service.load()
    try await Task.sleep(for: .milliseconds(20))
    try writeConfiguration([
      hook(.meetingSaved, try script("sleep 0.4")), hook(.dictationInserted, try script("exit 0")),
    ])
    var tasks: [Task<Void, Never>] = []
    tasks.append(service.notify(.meetingSaved, transcript: transcript()))
    for _ in 0..<(HookService.maximumQueuedNotifications + 4) {
      tasks.append(service.notify(.fileTranscribed, transcript: transcript()))
    }
    tasks.append(service.notify(.dictationInserted, transcript: transcript()))
    for task in tasks { await task.value }
    XCTAssertFalse(logLines.contains { $0.hasPrefix("[hooks] dropped") }, "\(logLines)")
    XCTAssertEqual(logLines.filter { $0.contains("event=dictation.inserted") }.count, 1)
  }

  func testEventTimeIsTheTimeOfTheEventNotOfItsTurnInTheQueue() async throws {
    let command = try script(
      #"t=$(sed -n 's/.*"time":"\([^"]*\)".*/\1/p'); sleep 2.1; expr "$t" "<" "$1" >/dev/null"#)
    let service = try makeService([hook(.meetingSaved, command, args: ["placeholder"])])
    let formatter = ISO8601DateFormatter()
    let threshold = formatter.string(from: Date().addingTimeInterval(1))
    try writeConfiguration([hook(.meetingSaved, command, args: [threshold])])
    let first = service.notify(.meetingSaved, transcript: transcript())
    let second = service.notify(.meetingSaved, transcript: transcript())
    await first.value
    await second.value
    let runs = logLines.filter { $0.hasPrefix("[hooks] run") }
    XCTAssertEqual(runs.count, 2)
    XCTAssertTrue(runs.allSatisfy { $0.contains("reason=none") }, "\(runs)")
  }

  func testFileEventOfTheCLIAndOfTheAppIsOneHandlerWithOneRecord() async throws {
    let command = try script(
      #"in=$(cat); echo "$in" | grep -q '"event":"file.transcribed"' || exit 3; echo "$in" | grep -q '"source":"talk.m4a"' || exit 4; echo "$in" | grep -q '"diarizationMethod":"asr-only"' || exit 5"#
    )
    let service = try makeService([hook(.fileTranscribed, command)])
    let output = FileRecognitionOutput(
      segments: [TranscriptSegment(start: 0, end: 1, text: "hi", speakerID: "1")],
      diarizationMethod: "asr-only", audit: nil, asrWarnings: [], splitCandidates: [])
    await RecognitionCommandRunner.announceFile(
      output, source: "talk.m4a", duration: 1, hooks: service)
    let runs = logLines.filter { $0.hasPrefix("[hooks] run") }
    XCTAssertEqual(runs.count, 1)
    XCTAssertTrue(runs[0].contains("reason=none"), runs[0])
    let record = FileTranscriptionWorkflow.completedTranscript(
      source: "talk.m4a", duration: 1, identifySpeakers: true, output: output)
    XCTAssertTrue(record.complete)
    XCTAssertEqual(record.processedUntil, 1)
    let workflow = FileTranscriptionWorkflow(
      modes: ModeCoordinator(), writer: { throw CocoaError(.fileNoSuchFile) })
    var appRecord: FileTranscript? = workflow.makeTranscript(
      source: "talk.m4a", duration: 1, identifySpeakers: true)
    workflow.apply(output, duration: 1, to: &appRecord)
    _ = workflow.finish(.success(()), transcript: &appRecord, identifySpeakers: true)
    appRecord?.startedAt = record.startedAt
    let appJSON = try XCTUnwrap(appRecord).json()
    XCTAssertEqual(appJSON, try record.json(), "one record for the app and for the CLI")
    let appPayload = try XCTUnwrap(
      HookPayload.data(
        event: .fileTranscribed, text: "hi", transcript: try XCTUnwrap(appRecord),
        date: Date(timeIntervalSince1970: 0)))
    let cliPayload = try XCTUnwrap(
      HookPayload.data(
        event: .fileTranscribed, text: "hi", transcript: record,
        date: Date(timeIntervalSince1970: 0)))
    XCTAssertEqual(appPayload, cliPayload, "one event JSON for the app and for the CLI")
    let silent = FileRecognitionOutput(
      segments: [], diarizationMethod: "asr-only", audit: nil, asrWarnings: [],
      splitCandidates: [])
    await RecognitionCommandRunner.announceFile(
      silent, source: "quiet.m4a", duration: 1, hooks: service)
    XCTAssertEqual(logLines.filter { $0.hasPrefix("[hooks] run") }.count, 1)
  }
}

extension Result {
  fileprivate var failureValue: Failure? {
    if case .failure(let error) = self { return error }
    return nil
  }
}
