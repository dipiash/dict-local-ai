import Darwin
import DictApplication
import DictCore
import Foundation

// Run recognition measurements through the development CLI.
enum RecognitionMode: String, Equatable, CaseIterable {
  case file, meeting
}

struct RecognitionOptions: Equatable {
  let input: String
  let mode: RecognitionMode
  let output: String
  var microphoneAudio: String? = nil
}

enum RecognitionCommand: Equatable {
  case help
  case run(RecognitionOptions)
  case mixPlayback(PlaybackMixOptions)
  case export(recordingID: String, output: String)
  case measureDictation(audio: String, runs: Int, output: String, longAudio: String?, longRuns: Int)
  case invalid(String)
}

enum RecognitionArguments {
  static let flag = "--recognize-audio"
  static let exportFlag = "--export-recognition-report"
  static let measureFlag = "--measure-dictation-latency"
  static let mixFlag = "--mix-playback-audio"
  static let usage = """
    Usage: DictLocalAI --recognize-audio <audio-file> --recognition-mode file|meeting --report-json <json-file> [--microphone-audio <audio-file>]
           DictLocalAI --recognize-audio --help

    Runs the same recognition code as the app without windows and writes one JSON file.
    Exit codes: 0 success, 1 processing error, 2 wrong arguments.
    """

  // Leave normal launches to AppKit when the command flag is absent.
  static func parse(_ arguments: [String]) -> RecognitionCommand? {
    if let index = arguments.firstIndex(of: exportFlag) {
      let rest = Array(arguments[(index + 1)...])
      guard rest.count == 3, !rest[0].hasPrefix("--"), rest[1] == "--report-json",
        !rest[2].hasPrefix("--")
      else { return .invalid("Usage: --export-recognition-report <id> --report-json <file>") }
      return .export(recordingID: rest[0], output: rest[2])
    }
    if let index = arguments.firstIndex(of: measureFlag) {
      let rest = Array(arguments[(index + 1)...])
      let usage =
        "Usage: \(measureFlag) <audio-file> --runs <count, at least 1> --report-json <json-file>"
        + " [--long-audio <audio-file> --long-runs <count, at least 1>]"
      guard rest.count == 5 || rest.count == 9, !rest[0].hasPrefix("--"), rest[1] == "--runs",
        let runs = Int(rest[2]), runs >= 1, rest[3] == "--report-json", !rest[4].hasPrefix("--")
      else { return .invalid(usage) }
      if rest.count == 5 {
        return .measureDictation(
          audio: rest[0], runs: runs, output: rest[4], longAudio: nil, longRuns: 0)
      }
      guard rest[5] == "--long-audio", !rest[6].hasPrefix("--"), rest[7] == "--long-runs",
        let longRuns = Int(rest[8]), longRuns >= 1
      else { return .invalid(usage) }
      return .measureDictation(
        audio: rest[0], runs: runs, output: rest[4], longAudio: rest[6], longRuns: longRuns)
    }
    if let index = arguments.firstIndex(of: mixFlag) {
      return PlaybackMixOptions.parse(Array(arguments[(index + 1)...]))
    }
    guard let index = arguments.firstIndex(of: flag) else { return nil }
    var rest = Array(arguments[(index + 1)...])
    if rest.contains("--help") { return .help }
    var input: String?
    var mode: String?
    var output: String?
    var microphone: String?
    while !rest.isEmpty {
      let item = rest.removeFirst()
      switch item {
      case "--recognition-mode", "--report-json", "--microphone-audio":
        guard let value = rest.first, !value.hasPrefix("--") else {
          return .invalid("Missing value for \(item).")
        }
        rest.removeFirst()
        switch item {
        case "--recognition-mode": mode = value
        case "--microphone-audio": microphone = value
        default: output = value
        }
      default:
        if item.hasPrefix("--") { return .invalid("Unknown option \(item).") }
        guard input == nil else { return .invalid("Only one input file is allowed.") }
        input = item
      }
    }
    guard let input else { return .invalid("The audio file is missing.") }
    guard let mode else { return .invalid("--recognition-mode is required (file or meeting).") }
    guard let parsedMode = RecognitionMode(rawValue: mode) else {
      return .invalid("Unknown mode \(mode). Use file or meeting.")
    }
    guard let output else { return .invalid("--report-json is required.") }
    guard parsedMode == .meeting || microphone == nil else {
      return .invalid("--microphone-audio requires meeting mode.")
    }
    return .run(
      RecognitionOptions(
        input: input, mode: parsedMode, output: output, microphoneAudio: microphone))
  }
}

enum RecognitionTimingValue: Encodable, Equatable {
  case seconds(Double)
  case notInstrumented

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .seconds(let value): try container.encode(value)
    case .notInstrumented: try container.encode("not_instrumented")
    }
  }
}

struct RecognitionReport: Encodable {
  struct Input: Encodable {
    var path: String
    var duration: Double?
  }
  typealias Model = SavedRecognition.Model
  typealias Hardware = SavedRecognition.Hardware
  struct Segment: Encodable {
    var start: Double
    var end: Double
    var speaker: String?
    var text: String
    var channel: String?
  }
  typealias Word = SavedRecognition.Word

  typealias Turn = SavedRecognition.Turn

  var runId = UUID().uuidString
  var codeSha = RecognitionProvenance.codeSha
  var codeDirty: Bool? = RecognitionProvenance.codeDirty
  var mode: String
  var input: Input
  var models: [String: Model] = [:]
  var hardware = RecognitionProvenance.hardware()
  var segments: [Segment] = []
  var words: [Word] = []
  var diarizerTurns: [Turn]?
  var timings: [String: RecognitionTimingValue] = [:]
  var errors: [String] = []
  var warnings: [String] = []

  func data() throws -> Data {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self)
  }
}

struct RecognitionCommandError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

enum RecognitionExitStatus {
  static let success: Int32 = 0
  static let processing: Int32 = 1
  static let arguments: Int32 = 2
}

@MainActor
private final class MeetingTranscriptCollector {
  var final: (segments: [TranscriptSegment], audit: DiarizationAudit)?
  var failure: Error?
}

@MainActor
enum RecognitionCommandRunner {
  static func start(_ command: RecognitionCommand) -> Never {
    switch command {
    case .help:
      print(RecognitionArguments.usage)
      exit(RecognitionExitStatus.success)
    case .invalid(let message):
      FileHandle.standardError.write(Data("\(message)\n\n\(RecognitionArguments.usage)\n".utf8))
      exit(RecognitionExitStatus.arguments)
    case .export(let id, let output):
      exit(exportSaved(id: id, to: output))
    case .mixPlayback(let options):
      Task { @MainActor in exit(await PlaybackMixRunner.run(options)) }
      dispatchMain()
    case .measureDictation(let audio, let runs, let output, let longAudio, let longRuns):
      setenv(
        "DICT_LOG_DIR",
        FileManager.default.temporaryDirectory
          .appendingPathComponent("dict-headless-logs")
          .appendingPathComponent(UUID().uuidString).path,
        0)
      Task { @MainActor in
        exit(
          await DictationLatencyMeasurement.run(
            audio: audio, runs: runs, output: output, longAudio: longAudio, longRuns: longRuns))
      }
      dispatchMain()
    case .run(let options):
      // Keep measurement logs out of the app's own log folder; a folder set by the caller wins.
      setenv(
        "DICT_LOG_DIR",
        FileManager.default.temporaryDirectory
          .appendingPathComponent("dict-headless-logs")
          .appendingPathComponent(UUID().uuidString).path,
        0)
      Task { @MainActor in exit(await execute(options)) }
      dispatchMain()
    }
  }

  static func execute(_ options: RecognitionOptions) async -> Int32 {
    let inputURL = URL(fileURLWithPath: options.input).standardizedFileURL
    guard FileManager.default.fileExists(atPath: inputURL.path) else {
      printError("Input file not found: \(inputURL.path)")
      return RecognitionExitStatus.arguments
    }
    var report = RecognitionReport(
      mode: options.mode.rawValue, input: .init(path: inputURL.path, duration: nil))
    let started = ProcessInfo.processInfo.systemUptime
    do {
      // Validate the input file before loading recognition models.
      let duration = try AudioFileReader(url: inputURL).duration
      report.input.duration = duration
      let recognizer = RecognitionService()
      let loadStarted = ProcessInfo.processInfo.systemUptime
      try await loadModels(into: recognizer, report: &report, mode: options.mode)
      report.timings["model_load"] = .seconds(ProcessInfo.processInfo.systemUptime - loadStarted)
      switch options.mode {
      case .file:
        try await transcribeFile(inputURL, with: recognizer, report: &report)
      case .meeting:
        try await transcribeMeeting(
          inputURL, microphone: options.microphoneAudio, with: recognizer, report: &report)
      }
      report.timings["total"] = .seconds(ProcessInfo.processInfo.systemUptime - started)
      try write(report, to: options.output)
      return RecognitionExitStatus.success
    } catch {
      let message = L10n.error(error)
      printError(message)
      report.errors.append(message)
      report.timings["total"] = .seconds(ProcessInfo.processInfo.systemUptime - started)
      try? write(report, to: options.output)
      return RecognitionExitStatus.processing
    }
  }

  private static func printError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
  }

  private static func write(_ report: RecognitionReport, to path: String) throws {
    try report.data().write(to: URL(fileURLWithPath: path), options: .atomic)
  }

  // Restore installed models from their local receipts without fetching files.
  static func loadModels(
    into recognizer: RecognitionService, report: inout RecognitionReport, mode: RecognitionMode
  ) async throws {
    var loaded: Set<ManagedModel> = []
    var failures: [String] = []
    let setup = ModelSetup(environment: HuggingFaceModelEnvironment(recognizer: recognizer))
    await setup.restore(ManagedModel.allCases) { kind, event in
      switch event {
      case .loaded: loaded.insert(kind)
      case .invalidReceipt: failures.append("\(kind.title): the saved model files did not verify")
      case .failed(let error): failures.append("\(kind.title): \(L10n.error(error))")
      case .checking: break
      }
    }
    for kind in ManagedModel.allCases where !loaded.contains(kind) {
      let detail = failures.first { $0.hasPrefix(kind.title) } ?? "\(kind.title): not installed"
      throw RecognitionCommandError(
        "Model is not ready (\(detail)). Install it in the app settings; this tool never downloads."
      )
    }
    let preset = mode == .file ? "fast128" : "fast32"
    report.models["asr"] = .init(
      name: "parakeet-ultra", repository: ManagedModel.ultra.repository,
      revision: HuggingFaceModels.read(.ultra)?.revision, preset: nil)
    report.models["diarization"] = .init(
      name: "nemotron-3-diarization", repository: ManagedModel.nemotron.repository,
      revision: HuggingFaceModels.read(.nemotron)?.revision, preset: preset)
  }

  private static func transcribeFile(
    _ url: URL, with recognizer: RecognitionService, report: inout RecognitionReport
  ) async throws {
    let stages = StageTimings()
    let began = ProcessInfo.processInfo.systemUptime
    // The same call and the same defaults as FileTranscriptionSession.
    let output = try await recognizer.transcribeFile(
      url, session: RecognitionSession(), identifySpeakers: true, compareChunks: true,
      update: { _, _, _ in },
      stage: { _ in stages.mark() })
    let finished = ProcessInfo.processInfo.systemUptime
    report.timings["recognize_total"] = .seconds(finished - began)
    let marks = stages.values()
    // Stage order in transcribeFile: transcript prepared, speakers search, matching words.
    if marks.count >= 3 {
      report.timings["asr"] = .seconds(marks[0] - began)
      report.timings["diarization"] = .seconds(marks[2] - marks[1])
      // A fourth mark is the first Nemotron replay: replays and what follows get their own key.
      let replaysStart = marks.count > 3 ? marks[3] : finished
      report.timings["alignment_and_review"] = .seconds(replaysStart - marks[2])
      if marks.count > 3 {
        report.timings["voice_review_replays"] = .seconds(finished - replaysStart)
      }
    } else {
      for key in ["asr", "diarization", "alignment_and_review"] {
        report.timings[key] = .notInstrumented
      }
    }
    fill(&report, segments: output.segments, audit: output.audit)
  }

  private static func transcribeMeeting(
    _ url: URL, microphone: String?, with recognizer: RecognitionService,
    report: inout RecognitionReport
  ) async throws {
    let collector = MeetingTranscriptCollector()
    let tracks = try await MeetingTracks.make(
      recognizer: recognizer, withOwnVoice: microphone != nil,
      onUpdate: { _, _ in }, onFailure: { collector.failure = $0 },
      onFinalize: { collector.final = ($0, $1) },
      onOwnVoiceFailure: { _ in })
    let system = tracks.system as? MeetingRecognitionPipeline
    let ownVoice = tracks.ownVoice as? MeetingRecognitionPipeline
    let outcome = try await MeetingFileReplay.run(
      system: url, ownVoice: microphone.map { URL(fileURLWithPath: $0).standardizedFileURL },
      tracks: tracks, systemPace: { await system?.waitForDrain() },
      ownVoicePace: { await ownVoice?.waitForDrain() })
    report.timings["feed_and_decode"] = .seconds(outcome.feedSeconds)
    report.timings["finish_and_final_alignment"] = .seconds(outcome.finishSeconds)
    for key in ["asr", "diarization", "alignment_and_review"] {
      report.timings[key] = .notInstrumented
    }
    report.warnings += try meetingWarnings(
      result: outcome.result, systemFailure: collector.failure, hasFinal: collector.final != nil,
      microphoneFailure: tracks.microphoneFailure)
    if let final = collector.final { fill(&report, segments: final.segments, audit: final.audit) }
  }

  static func meetingWarnings(
    result: Result<Void, Error>, systemFailure: Error?, hasFinal: Bool, microphoneFailure: Error?
  ) throws -> [String] {
    if case .failure(let error) = result { throw error }
    if let systemFailure { throw systemFailure }
    guard hasFinal else {
      throw RecognitionCommandError("The meeting pipeline finished without a final transcript.")
    }
    return microphoneFailure.map { ["microphone_failed: \(type(of: $0))"] } ?? []
  }

  static func fill(
    _ report: inout RecognitionReport, segments: [TranscriptSegment], audit: DiarizationAudit?
  ) {
    report.fill(
      segments: segments,
      recognition: SavedRecognition(
        segments: segments, audit: audit, models: report.models, hardware: report.hardware,
        codeSha: report.codeSha,
        codeDirty: report.codeDirty))
  }

  static func exportSaved(id: String, to path: String) -> Int32 {
    guard let uuid = UUID(uuidString: id) else {
      printError("The recording id is not a UUID: \(id)")
      return RecognitionExitStatus.arguments
    }
    do {
      guard let transcript = try RecordingDatabase.require().load(uuid) else {
        printError("No recording with id \(id).")
        return RecognitionExitStatus.processing
      }
      guard let report = RecognitionReport.saved(transcript, id: uuid) else {
        printError(
          "This recording has no saved recognition report (recorded by an older build, or the meeting was interrupted)."
        )
        return RecognitionExitStatus.processing
      }
      try write(report, to: path)
      return RecognitionExitStatus.success
    } catch {
      printError(L10n.error(error))
      return RecognitionExitStatus.processing
    }
  }
}

extension RecognitionReport {
  mutating func fill(segments: [TranscriptSegment], recognition: SavedRecognition) {
    self.segments = segments.map {
      .init(
        start: $0.start, end: $0.end, speaker: $0.speakerID, text: $0.text, channel: $0.channel)
    }
    fillRecognized(recognition)
  }

  static let meetingTimingKeys = [
    "model_load", "total", "feed_and_decode", "finish_and_final_alignment", "asr", "diarization",
    "alignment_and_review",
  ]
  static let fileTimingKeys = [
    "model_load", "total", "recognize_total", "asr", "diarization", "alignment_and_review",
    "voice_review_replays",
  ]

  mutating func markUnmeasuredTimings(mode: RecognitionMode = .meeting) {
    for key in (mode == .file ? Self.fileTimingKeys : Self.meetingTimingKeys)
    where timings[key] == nil {
      timings[key] = .notInstrumented
    }
  }

  fileprivate mutating func fillRecognized(_ recognition: SavedRecognition) {
    words = recognition.words
    diarizerTurns = recognition.diarizerTurns
  }

  static func saved(_ transcript: FileTranscript, id: UUID) -> RecognitionReport? {
    guard let recognition = transcript.recognition, let segments = recognition.segments else {
      return nil
    }
    let mode: RecognitionMode = recognition.mode == RecognitionMode.file.rawValue ? .file : .meeting
    var report = RecognitionReport(
      mode: mode.rawValue,
      input: .init(path: "history:\(id.uuidString)", duration: transcript.duration))
    report.codeSha = recognition.codeSha
    report.codeDirty = recognition.codeDirty
    report.hardware = recognition.hardware
    report.models = recognition.models
    report.markUnmeasuredTimings(mode: mode)
    report.segments = segments.map {
      .init(
        start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text, channel: $0.channel)
    }
    report.fillRecognized(recognition)
    report.warnings = recognition.warnings ?? []
    return report
  }
}

@MainActor
private final class StageTimings {
  private var marks: [Double] = []
  func mark() { marks.append(ProcessInfo.processInfo.systemUptime) }
  func values() -> [Double] { marks }
}
