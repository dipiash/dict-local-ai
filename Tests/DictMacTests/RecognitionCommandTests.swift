import DictCore
import XCTest

@testable import DictLocalAI

@MainActor
final class RecognitionCommandTests: IsolatedTestCase {
  private let flag = RecognitionArguments.flag

  func testNormalLaunchBypassesDevelopmentCommand() {
    XCTAssertNil(RecognitionArguments.parse([]))
    XCTAssertNil(RecognitionArguments.parse(["--check-localization"]))
    XCTAssertNil(RecognitionArguments.parse(["--help"]))
  }

  func testHelpIsAccepted() {
    XCTAssertEqual(RecognitionArguments.parse([flag, "--help"]), .help)
  }

  func testRecognitionArgumentsAcceptFileAndMeetingModes() {
    for mode in RecognitionMode.allCases {
      let command = RecognitionArguments.parse(
        [flag, "a.m4a", "--recognition-mode", mode.rawValue, "--report-json", "out.json"])
      XCTAssertEqual(
        command, .run(RecognitionOptions(input: "a.m4a", mode: mode, output: "out.json")))
    }
  }

  func testRecognitionOptionsAcceptedBeforeAudioPath() {
    let command = RecognitionArguments.parse(
      [flag, "--report-json", "o.json", "--recognition-mode", "file", "a.m4a"])
    XCTAssertEqual(
      command, .run(RecognitionOptions(input: "a.m4a", mode: .file, output: "o.json")))
  }

  func testRefusesBadArguments() {
    let bad: [[String]] = [
      [flag],
      [flag, "--recognition-mode", "file", "--report-json", "o.json"],
      [flag, "a.m4a", "--recognition-mode", "live", "--report-json", "o.json"],
      [flag, "a.m4a", "--report-json", "o.json"],
      [flag, "a.m4a", "--recognition-mode", "file"],
      [flag, "a.m4a", "b.m4a", "--recognition-mode", "file", "--report-json", "o.json"],
      [flag, "a.m4a", "--recognition-mode", "--report-json", "o.json"],
      [flag, "a.m4a", "--recognition-mode", "file", "--report-json", "o.json", "--extra"],
    ]
    for arguments in bad {
      guard case .invalid = RecognitionArguments.parse(arguments) else {
        return XCTFail("Expected invalid for \(arguments)")
      }
    }
  }

  func testSpeechIntervalsOptionIsMeetingOnlyAndOffByDefault() {
    let base = [flag, "a.wav", "--report-json", "o.json"]
    XCTAssertEqual(
      RecognitionArguments.parse(base + ["--recognition-mode", "meeting"]),
      .run(RecognitionOptions(input: "a.wav", mode: .meeting, output: "o.json")))
    XCTAssertEqual(
      RecognitionArguments.parse(
        base + ["--recognition-mode", "meeting", "--speech-intervals", "v.json"]),
      .run(
        RecognitionOptions(
          input: "a.wav", mode: .meeting, output: "o.json", speechIntervals: "v.json")))
    guard
      case .invalid = RecognitionArguments.parse(
        base + ["--recognition-mode", "file", "--speech-intervals", "v.json"])
    else { return XCTFail("file mode must refuse --speech-intervals") }
  }

  func testReportHasNoWindowGateKeyWithoutTheOption() throws {
    var report = RecognitionReport(mode: "meeting", input: .init(path: "/a.wav", duration: 1))
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    XCTAssertNil(object["window_gate"])
    report.windowGate = [.init(readStart: 0, readEnd: 14, decoded: false)]
    object = try XCTUnwrap(JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    XCTAssertEqual((object["window_gate"] as? [[String: Any]])?.first?["decoded"] as? Bool, false)
  }

  func testRemovedExperimentFlagsAreRefused() {
    let base = [flag, "a.wav", "--report-json", "o.json"]
    let removed: [[String]] = [
      ["--recognition-mode", "meeting", "--refine-speakers", "/m"],
      ["--recognition-mode", "meeting", "--speaker-model", "campplus"],
      ["--recognition-mode", "file", "--vad-gate", "/m"],
      ["--recognition-mode", "file", "--sequential-read"],
    ]
    for extra in removed {
      guard case .invalid(let message) = RecognitionArguments.parse(base + extra) else {
        return XCTFail("Expected invalid for \(extra)")
      }
      XCTAssertTrue(message.hasPrefix("Unknown option"), message)
    }
  }

  func testMatchProfilesOptionWorksInBothModesAndIsOffByDefault() {
    for mode in RecognitionMode.allCases {
      let base = [flag, "a.m4a", "--recognition-mode", mode.rawValue, "--report-json", "o.json"]
      guard case .run(let plain) = RecognitionArguments.parse(base) else {
        return XCTFail("not accepted")
      }
      XCTAssertNil(plain.matchProfiles)
      guard case .run(let options) = RecognitionArguments.parse(base + ["--match-profiles", "dir"])
      else { return XCTFail("not accepted") }
      XCTAssertEqual(options.matchProfiles, "dir")
    }
    XCTAssertEqual(
      RecognitionArguments.parse(
        [
          flag, "a.m4a", "--recognition-mode", "file", "--report-json", "o.json",
          "--match-profiles",
        ]),
      .invalid("Missing value for --match-profiles."))
  }

  func testMatchReportListsSpeakersAndOnlyRepliesThatDifferFromTheSpeaker() throws {
    func at(_ degrees: Double) -> [Float] {
      let radians = degrees * Double.pi / 180
      return [Float(cos(radians)), Float(sin(radians)), 0, 0]
    }
    let matcher = try VoiceProfileMatcher(profiles: [
      .init(label: "A", vectors: [at(0)]), .init(label: "B", vectors: [at(90)]),
    ])
    let segments = [
      TranscriptSegment(start: 0, end: 6, text: "one", speakerID: "1"),
      TranscriptSegment(start: 6, end: 9, text: "two", speakerID: "1"),
      TranscriptSegment(start: 9, end: 10, text: "three", speakerID: "1"),
    ]
    let vectors = [at(5), at(85), at(5)]
    let outcome = SpeakerProfileMatching.match(segments: segments, matcher: matcher) {
      vectors[segments.firstIndex(of: $0) ?? 0]
    }
    let match = SpeakerMatchReport(
      outcome: outcome, segments: segments, settings: matcher.settings, profiles: 2,
      modelID: "model")
    XCTAssertEqual(match.speakers.map(\.candidate), ["A"])
    XCTAssertEqual(match.replies.count, 1)
    XCTAssertEqual(match.replies[0].segment, 1)
    XCTAssertEqual(match.replies[0].assigned, "B")
    XCTAssertEqual(match.replies[0].start, 6)
    XCTAssertEqual(match.replies[0].candidate, "B")
    XCTAssertEqual(match.replies[0].decision, "match")
  }

  func testMatchesDoNotChangeSegmentsOfTheReport() throws {
    var report = RecognitionReport(mode: "meeting", input: .init(path: "/a.m4a", duration: 4))
    let segment = TranscriptSegment(start: 0, end: 3, text: "hello", speakerID: "s1", channel: nil)
    RecognitionCommandRunner.fill(&report, segments: [segment], audit: nil)
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    XCTAssertNil(object["speaker_matches"])
    let before = try JSONSerialization.data(
      withJSONObject: object["segments"] as Any, options: .sortedKeys)
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "A", vectors: [[1, 0, 0, 0]])])
    let outcome = SpeakerProfileMatching.match(segments: [segment], matcher: matcher) { _ in
      [1, 0, 0, 0]
    }
    report.speakerMatches = SpeakerMatchReport(
      outcome: outcome, segments: [segment], settings: matcher.settings, profiles: 1,
      modelID: "model")
    object = try XCTUnwrap(JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    let after = try JSONSerialization.data(
      withJSONObject: object["segments"] as Any, options: .sortedKeys)
    XCTAssertEqual(after, before)
    let matches = try XCTUnwrap(object["speaker_matches"] as? [String: Any])
    XCTAssertEqual(
      (matches["speakers"] as? [[String: Any]])?.first?["decision"] as? String, "match")
    XCTAssertEqual(matches["minimum_margin"] as? Double, 0.05)
  }

  func testGateDecodesOnlyWindowsOverlappingSpeech() {
    let gate = SpeechIntervalGate(intervals: [10...12])
    XCTAssertTrue(gate.decodes(readStart: 0, readEnd: 10.5))
    XCTAssertTrue(gate.decodes(readStart: 11, readEnd: 30))
    XCTAssertFalse(gate.decodes(readStart: 0, readEnd: 10))
    XCTAssertFalse(gate.decodes(readStart: 12, readEnd: 20))
    XCTAssertFalse(SpeechIntervalGate(intervals: []).decodes(readStart: 0, readEnd: 5))
  }

  func testGateFileMustHaveStartEndPairs() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "gate-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("[[1.0, 2.5],[4,5]]".utf8).write(to: url)
    XCTAssertEqual(try SpeechIntervalGate.load(url.path).intervals, [1.0...2.5, 4...5])
    try Data("[[3, 1]]".utf8).write(to: url)
    XCTAssertThrowsError(try SpeechIntervalGate.load(url.path))
    try Data("[[2, 2]]".utf8).write(to: url)
    XCTAssertThrowsError(try SpeechIntervalGate.load(url.path))
  }

  func testPipelineWithoutAGateNeverSkipsAWindow() {
    XCTAssertFalse(MeetingRecognitionPipeline.gateSkips(nil, readStart: 0, readEnd: 14))
    XCTAssertTrue(
      MeetingRecognitionPipeline.gateSkips({ _, _ in false }, readStart: 0, readEnd: 14))
    XCTAssertFalse(
      MeetingRecognitionPipeline.gateSkips({ _, _ in true }, readStart: 0, readEnd: 14))
  }

  func testReportReadsSnakeCaseKeysAndMarksAbsentTimings() throws {
    var report = RecognitionReport(mode: "file", input: .init(path: "/a.m4a", duration: 1.5))
    report.timings = ["asr": .seconds(2), "diarization": .notInstrumented]
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    XCTAssertNotNil(object["run_id"])
    XCTAssertNotNil(object["code_sha"])
    let timings = try XCTUnwrap(object["timings"] as? [String: Any])
    XCTAssertEqual(timings["asr"] as? Double, 2)
    XCTAssertEqual(timings["diarization"] as? String, "not_instrumented")
  }

  func testFillKeepsDiarizerTurnsApartFromTranscriptSegments() throws {
    var report = RecognitionReport(mode: "meeting", input: .init(path: "/a.m4a", duration: 4))
    let audit = DiarizationAudit(
      source: "test", duration: 4, method: "nemotron3-fast32", words: [],
      rawTurns: [
        SpeakerTurn(id: "s1", start: 0, end: 2), SpeakerTurn(id: "s2", start: 1.5, end: 3),
      ])
    let segment = TranscriptSegment(
      start: 0, end: 3, text: "hello", speakerID: "s1", channel: nil)
    RecognitionCommandRunner.fill(&report, segments: [segment], audit: audit)
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    let turns = try XCTUnwrap(object["diarizer_turns"] as? [[String: Any]])
    XCTAssertEqual(turns.count, 2)
    XCTAssertEqual(turns[1]["id"] as? String, "s2")
    XCTAssertEqual(turns[1]["start"] as? Double, 1.5)
    XCTAssertEqual((object["segments"] as? [[String: Any]])?.count, 1)
  }

  func testFillWithoutAuditOmitsDiarizerTurns() throws {
    var report = RecognitionReport(mode: "file", input: .init(path: "/a.m4a", duration: 1))
    RecognitionCommandRunner.fill(&report, segments: [], audit: nil)
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    XCTAssertNil(object["diarizer_turns"])
  }

  func testFillWithAuditWithoutTurnsWritesAnEmptyArray() throws {
    var report = RecognitionReport(mode: "meeting", input: .init(path: "/a.m4a", duration: 1))
    let audit = DiarizationAudit(
      source: "test", duration: 1, method: "nemotron3-fast32", words: [], rawTurns: [])
    RecognitionCommandRunner.fill(&report, segments: [], audit: audit)
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    XCTAssertEqual((object["diarizer_turns"] as? [Any])?.count, 0)
  }

  private func run(_ prepare: (URL) throws -> URL) async throws -> (Int32, [String: Any]?) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = try prepare(folder)
    let output = folder.appendingPathComponent("out.json")
    let code = await RecognitionCommandRunner.execute(
      RecognitionOptions(input: input.path, mode: .file, output: output.path))
    let json = (try? Data(contentsOf: output)).flatMap {
      try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
    }
    return (code, json)
  }

  func testAbsentFileIsAnArgumentFailure() async throws {
    let (code, json) = try await run { $0.appendingPathComponent("missing.m4a") }
    XCTAssertEqual(code, RecognitionExitStatus.arguments)
    XCTAssertNil(json)
  }

  func testBlankFileFailsWithProcessingFailure() async throws {
    let (code, json) = try await run {
      let url = $0.appendingPathComponent("empty.m4a")
      try Data().write(to: url)
      return url
    }
    XCTAssertEqual(code, RecognitionExitStatus.processing)
    XCTAssertFalse(((json?["errors"] as? [String]) ?? []).isEmpty)
  }

  func testBrokenFileFailsWithProcessingFailure() async throws {
    let (code, json) = try await run {
      let url = $0.appendingPathComponent("broken.m4a")
      try Data("not audio at all".utf8).write(to: url)
      return url
    }
    XCTAssertEqual(code, RecognitionExitStatus.processing)
    XCTAssertFalse(((json?["errors"] as? [String]) ?? []).isEmpty)
  }

  func testMixPlaybackArgumentsNeedAllFourValues() {
    let full = [
      RecognitionArguments.mixFlag, "s.m4a", "--microphone-audio", "m.m4a", "--report-json",
      "r.json", "--output-audio", "o.m4a",
    ]
    XCTAssertEqual(
      RecognitionArguments.parse(full),
      .mixPlayback(
        PlaybackMixOptions(system: "s.m4a", microphone: "m.m4a", report: "r.json", output: "o.m4a"))
    )
    for index in [1, 2, 4, 6] {
      var partial = full
      partial.removeSubrange(index..<min(index + 2, full.count))
      guard case .invalid = RecognitionArguments.parse(partial) else {
        return XCTFail("Expected invalid without the item at \(index)")
      }
    }
    guard case .invalid = RecognitionArguments.parse(full + ["--extra"]) else {
      return XCTFail("Expected invalid with an unknown option")
    }
  }

  func testMixPlaybackSummaryCountsSecondsOfTheIntervals() {
    let summary = PlaybackMixRunner.summary(intervals: [1...3, 10...10.5], duration: 20)
    XCTAssertEqual(summary, .init(duration: 20, microphoneSeconds: 2.5, intervals: 2))
  }

  private func mixFixture(
    segment: String
  ) throws -> (options: PlaybackMixOptions, folder: URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let system = folder.appendingPathComponent("system.wav")
    let microphone = folder.appendingPathComponent("mic.wav")
    try SyntheticTones.write(system, hertz: 440, amplitude: 0.2, seconds: 5)
    try SyntheticTones.write(microphone, hertz: 1_000, amplitude: 0.5, seconds: 5)
    let report = folder.appendingPathComponent("report.json")
    try Data("{\"segments\":[\(segment)]}".utf8).write(to: report)
    return (
      PlaybackMixOptions(
        system: system.path, microphone: microphone.path, report: report.path,
        output: folder.appendingPathComponent("out.m4a").path), folder
    )
  }

  private func microphoneLevels(_ options: PlaybackMixOptions) async throws -> (
    heard: Double, silent: Double, code: Int32
  ) {
    let code = await PlaybackMixRunner.run(options)
    guard code == RecognitionExitStatus.success else { return (0, 0, code) }
    let samples = try SyntheticTones.samples(of: URL(fileURLWithPath: options.output))
    return (
      SyntheticTones.level(samples, hertz: 1_000, from: 2.2, to: 2.8),
      SyntheticTones.level(samples, hertz: 1_000, from: 0.2, to: 1.5), code
    )
  }

  func testMixCommandPlaysAMicrophoneReplyThatHasAChannelAndNoSpeaker() async throws {
    let (options, folder) = try mixFixture(
      segment: #"{"start":2,"end":3,"text":"","channel":"microphone"}"#)
    defer { try? FileManager.default.removeItem(at: folder) }
    let levels = try await microphoneLevels(options)
    XCTAssertEqual(levels.code, RecognitionExitStatus.success)
    XCTAssertEqual(levels.heard, 0.5, accuracy: 0.08)
    XCTAssertLessThan(levels.silent, 0.01)
  }

  func testMixCommandStillReadsTheSpeakerLabelOfAReportWithoutChannels() async throws {
    let (options, folder) = try mixFixture(
      segment: #"{"start":2,"end":3,"text":"","speaker":"mic-1"}"#)
    defer { try? FileManager.default.removeItem(at: folder) }
    let levels = try await microphoneLevels(options)
    XCTAssertEqual(levels.heard, 0.5, accuracy: 0.08)
  }

  func testMixCommandKeepsTheMicrophoneSilentForASystemReply() async throws {
    let (options, folder) = try mixFixture(
      segment: #"{"start":2,"end":3,"text":"","speaker":"1","channel":"system"}"#)
    defer { try? FileManager.default.removeItem(at: folder) }
    let levels = try await microphoneLevels(options)
    XCTAssertLessThan(levels.heard, 0.01)
  }

  func testMixCommandRefusesAnOutputThatIsTheSystemInputAndKeepsIt() async throws {
    var (options, folder) = try mixFixture(
      segment: #"{"start":2,"end":3,"text":"","channel":"microphone"}"#)
    defer { try? FileManager.default.removeItem(at: folder) }
    let before = try Data(contentsOf: URL(fileURLWithPath: options.system))
    options = PlaybackMixOptions(
      system: options.system, microphone: options.microphone, report: options.report,
      output: options.system)
    let code = await PlaybackMixRunner.run(options)
    XCTAssertEqual(code, RecognitionExitStatus.arguments)
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: options.system)), before)
  }

  func testReportKeepsTheChannelOfASegmentAndOmitsAMissingOne() throws {
    var report = RecognitionReport(mode: "meeting", input: .init(path: "/a.m4a", duration: 5))
    let recognition = SavedRecognition(
      segments: [], audit: nil, models: [:], hardware: .init(model: "", macos: "", ramBytes: 0),
      codeSha: "x", codeDirty: nil)
    report.fill(
      segments: [
        TranscriptSegment(start: 0, end: 1, text: "a", channel: OwnVoice.channel),
        TranscriptSegment(start: 1, end: 2, text: "b"),
      ], recognition: recognition)
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data()) as? [String: Any])
    let segments = try XCTUnwrap(object["segments"] as? [[String: Any]])
    XCTAssertEqual(segments[0]["channel"] as? String, OwnVoice.channel)
    XCTAssertNil(segments[1]["channel"])
  }

  func testTheOwnerProfileIsDroppedFromTheMatchCandidatesByLabelAndByVector() {
    typealias Profile = VoiceProfileMatcher.Profile
    let owner = Profile(label: "me", vectors: [[1, 0, 0]])
    let anna = Profile(label: "anna", vectors: [[0, 1, 0]])
    let sameLabel = Profile(label: "me", vectors: [[0, 0, 1]])
    let sameVector = Profile(label: "copy", vectors: [[1, 0, 0], [0, 0, 1]])
    let kept = RecognitionCommandRunner.withoutOwner(
      [owner, anna, sameLabel, sameVector], owner: [owner])
    XCTAssertEqual(kept.map(\.label), ["anna"])
    XCTAssertEqual(
      RecognitionCommandRunner.withoutOwner([owner, anna], owner: []).map(\.label), ["me", "anna"])
  }

  func testAFolderWithOnlyTheOwnerProfileGivesAReportWithoutMatches() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try VoiceProfileFiles.write(
      .init(label: "me", vectors: [[1, 0, 0, 0]]), modelID: VoiceProfileModel.id, to: folder)
    let segments = [TranscriptSegment(start: 0, end: 1, text: "a", speakerID: "S1")]
    let report = try RecognitionCommandRunner.matchProfiles(
      folder: folder.path, audio: folder.appendingPathComponent("none.wav"),
      ownerProfile: folder.path, segments: segments)
    XCTAssertEqual(report.profiles, 0)
    XCTAssertTrue(report.speakers.isEmpty)
    XCTAssertTrue(report.replies.isEmpty)
  }
}
