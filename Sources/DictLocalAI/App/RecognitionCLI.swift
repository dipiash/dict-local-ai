import Darwin
import DictApplication
import DictCore
import Foundation
import Synchronization

enum RecognitionMode: String, Equatable, CaseIterable {
  case file, meeting
}

struct RecognitionOptions: Equatable {
  let input: String
  let mode: RecognitionMode
  let output: String
  var speechIntervals: String? = nil
  var microphoneAudio: String? = nil
  var matchProfiles: String? = nil
  var ownerProfile: String? = nil
}

enum RecognitionCommand: Equatable {
  case help
  case run(RecognitionOptions)
  case export(recordingID: String, output: String)
  case mixPlayback(PlaybackMixOptions)
  case measureDictation(
    audio: String, runs: Int, output: String, longAudio: String?, longRuns: Int)
  case invalid(String)
}

enum RecognitionArguments {
  static let flag = "--recognize-audio"
  static let exportFlag = "--export-recognition-report"
  static let mixFlag = "--mix-playback-audio"
  static let measureFlag = "--measure-dictation-latency"
  static let usage = """
    Usage: DictLocalAI --recognize-audio <audio-file> --recognition-mode file|meeting --report-json <json-file>
                       [--microphone-audio <audio-file>]
                       [--match-profiles <folder with profile vector files>]
                       [--owner-profile <folder with the owner's profile vector files>]
           DictLocalAI --export-recognition-report <recording-id> --report-json <json-file>
           DictLocalAI --mix-playback-audio <system-audio-file> --microphone-audio <audio-file>
                       --report-json <recognition report> --output-audio <m4a-file>
           DictLocalAI --measure-dictation-latency <audio-file> --runs <count> --report-json <json-file>
                       [--long-audio <audio-file> --long-runs <count>]
           DictLocalAI --recognize-audio --help

    Runs the same recognition code as the app without windows and writes one JSON file.
    --export-recognition-report writes the same JSON for a meeting or a file in history from the words and
    speaker intervals the app saved; it does not recognize again and needs a record made by a build that saves them.
    --measure-dictation-latency replays the file as a dictation, in real time, with the live preview off and on
    (alternating, after two warm-up runs). It writes the latency from stop to final text, never the text itself.
    Exit code 1 when the final text differs between runs.
    --mix-playback-audio writes the sound History plays for a meeting: the system file whole and the microphone
    file only around the microphone replies of the report. It writes no history and prints seconds, not text.
    Exit codes: 0 success, 1 processing error, 2 wrong arguments.
    """

  static func parse(_ arguments: [String]) -> RecognitionCommand? {
    if let index = arguments.firstIndex(of: exportFlag) {
      let rest = Array(arguments[(index + 1)...])
      guard rest.count == 3, !rest[0].hasPrefix("--"), rest[1] == "--report-json",
        !rest[2].hasPrefix("--")
      else { return .invalid("Usage: \(exportFlag) <recording-id> --report-json <json-file>") }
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
    var speechIntervals: String?
    var microphoneAudio: String?
    var matchProfiles: String?
    var ownerProfile: String?
    while !rest.isEmpty {
      let item = rest.removeFirst()
      switch item {
      case "--recognition-mode", "--report-json", "--speech-intervals", "--microphone-audio",
        "--match-profiles", "--owner-profile":
        guard let value = rest.first, !value.hasPrefix("--") else {
          return .invalid("Missing value for \(item).")
        }
        rest.removeFirst()
        switch item {
        case "--recognition-mode": mode = value
        case "--report-json": output = value
        case "--speech-intervals": speechIntervals = value
        case "--microphone-audio": microphoneAudio = value
        case "--match-profiles": matchProfiles = value
        default: ownerProfile = value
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
    if speechIntervals != nil && parsedMode != .meeting {
      return .invalid("--speech-intervals works only with --recognition-mode meeting.")
    }
    if microphoneAudio != nil && parsedMode != .meeting {
      return .invalid("--microphone-audio works only with --recognition-mode meeting.")
    }
    if ownerProfile != nil && microphoneAudio == nil {
      return .invalid("--owner-profile works only with --microphone-audio.")
    }
    return .run(
      RecognitionOptions(
        input: input, mode: parsedMode, output: output, speechIntervals: speechIntervals,
        microphoneAudio: microphoneAudio, matchProfiles: matchProfiles, ownerProfile: ownerProfile))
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

  struct WindowDecision: Encodable {
    var readStart: Double
    var readEnd: Double
    var decoded: Bool
  }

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
  var windowGate: [WindowDecision]?
  var speakerMatches: SpeakerMatchReport?
  var microphoneSpeakers: MicrophoneSpeakers.Summary?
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

struct SpeakerMatchReport: Encodable, Equatable {
  struct Speaker: Encodable, Equatable {
    var speaker: String
    var candidate: String?
    var similarity: Double
    var margin: Double?
    var decision: String
  }
  struct Reply: Encodable, Equatable {
    var segment: Int
    var start: Double
    var end: Double
    var speaker: String
    var assigned: String?
    var candidate: String?
    var similarity: Double
    var margin: Double?
    var decision: String
  }
  var modelId: String
  var threshold: Double
  var minimumMargin: Double
  var profiles: Int
  var speakers: [Speaker]
  var replies: [Reply]

  init(
    outcome: VoiceProfileMatcher.Outcome, segments: [TranscriptSegment],
    settings: VoiceProfileMatcher.Settings, profiles: Int, modelID: String
  ) {
    modelId = modelID
    threshold = settings.threshold
    minimumMargin = settings.margin
    self.profiles = profiles
    speakers = outcome.speakers.map {
      .init(
        speaker: $0.speaker, candidate: $0.decision.candidate, similarity: $0.decision.similarity,
        margin: $0.decision.margin, decision: $0.decision.verdict.rawValue)
    }
    replies = outcome.replies.filter(\.overridesSpeaker).map {
      .init(
        segment: $0.id, start: segments[$0.id].start, end: segments[$0.id].end, speaker: $0.speaker,
        assigned: $0.candidate, candidate: $0.own.candidate, similarity: $0.own.similarity,
        margin: $0.own.margin,
        decision: $0.own.verdict.rawValue)
    }
  }
}

struct SpeechIntervalGate: Sendable {
  let intervals: [ClosedRange<Double>]

  static func load(_ path: String) throws -> SpeechIntervalGate {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let pairs = try JSONDecoder().decode([[Double]].self, from: data)
    let ranges = try pairs.map { pair -> ClosedRange<Double> in
      guard pair.count == 2, pair[0].isFinite, pair[1].isFinite, pair[0] < pair[1] else {
        throw RecognitionCommandError("Speech intervals must be [start, end] pairs in seconds.")
      }
      return pair[0]...pair[1]
    }
    return SpeechIntervalGate(intervals: ranges)
  }

  func decodes(readStart: Double, readEnd: Double) -> Bool {
    intervals.contains { $0.lowerBound < readEnd && $0.upperBound > readStart }
  }
}

final class WindowGateLog: Sendable {
  private let items = Mutex<[RecognitionReport.WindowDecision]>([])
  func record(_ decision: RecognitionReport.WindowDecision) {
    items.withLock { $0.append(decision) }
  }
  var decisions: [RecognitionReport.WindowDecision] { items.withLock { $0 } }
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
  var microphone: MicrophoneSpeakers.Final?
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

  static func announceFile(
    _ output: FileRecognitionOutput, source: String, duration: Double, hooks: HookService
  ) async {
    guard FileTranscriptionWorkflow.completion(of: output).sendsFileHook else { return }
    let transcript = FileTranscriptionWorkflow.completedTranscript(
      source: source, duration: duration, identifySpeakers: true, output: output)
    let event = hooks.fileTranscribed(transcript)
    await withTaskCancellationHandler {
      await event.value
    } onCancel: {
      event.cancel()
    }
  }

  static func execute(
    _ options: RecognitionOptions, hooks: HookService = liveHooks(),
    makeRecognizer: FileRecognizerFactory = liveFileRecognizer
  ) async -> Int32 {
    let inputURL = URL(fileURLWithPath: options.input).standardizedFileURL
    guard FileManager.default.fileExists(atPath: inputURL.path) else {
      printError("Input file not found: \(inputURL.path)")
      return RecognitionExitStatus.arguments
    }
    if let microphone = options.microphoneAudio,
      !FileManager.default.fileExists(atPath: microphone)
    {
      printError("Microphone file not found: \(microphone)")
      return RecognitionExitStatus.arguments
    }
    var report = RecognitionReport(
      mode: options.mode.rawValue, input: .init(path: inputURL.path, duration: nil))
    let started = ProcessInfo.processInfo.systemUptime
    do {
      switch options.mode {
      case .file:
        let output = try await runFile(
          inputURL, report: &report, hooks: hooks, makeRecognizer: makeRecognizer,
          beforeHooks: { output, report in
            if speakerSearchFailed(output) { report.errors += output.asrWarnings }
            if let folder = options.matchProfiles {
              report.speakerMatches = try matchProfiles(
                folder: folder, audio: inputURL, segments: output.segments)
            }
            report.timings["total"] = .seconds(ProcessInfo.processInfo.systemUptime - started)
            try write(report, to: options.output)
          })
        if speakerSearchFailed(output) {
          output.asrWarnings.forEach(printError)
          return RecognitionExitStatus.processing
        }
      case .meeting:
        report.input.duration = try AudioFileReader(url: inputURL).duration
        let recognizer = RecognitionService()
        let loadStarted = ProcessInfo.processInfo.systemUptime
        try await loadModels(into: recognizer, report: &report, mode: options.mode)
        report.timings["model_load"] = .seconds(ProcessInfo.processInfo.systemUptime - loadStarted)
        let segments = try await transcribeMeeting(
          inputURL, with: recognizer, report: &report, options: options)
        if let folder = options.matchProfiles {
          report.speakerMatches = try matchProfiles(
            folder: folder, audio: inputURL,
            microphoneAudio: options.microphoneAudio.map { URL(fileURLWithPath: $0) },
            ownerProfile: options.ownerProfile, segments: segments)
        }
        report.timings["total"] = .seconds(ProcessInfo.processInfo.systemUptime - started)
        try write(report, to: options.output)
      }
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

  static func speakerSearchFailed(_ output: FileRecognitionOutput) -> Bool {
    if case .diarizationFailed = FileTranscriptionWorkflow.completion(of: output) { return true }
    return false
  }

  static func liveHooks() -> HookService {
    HookService.make(isEnabled: { PreferencesFactory.make().hooksEnabled })
  }

  typealias FileRecognizerFactory =
    @MainActor (inout RecognitionReport) async throws -> any FileRecognizing

  static let liveFileRecognizer: FileRecognizerFactory = { report in
    let recognizer = RecognitionService()
    try await loadModels(into: recognizer, report: &report, mode: .file)
    return recognizer
  }

  static func runFile(
    _ url: URL, report: inout RecognitionReport, hooks: HookService,
    makeRecognizer: FileRecognizerFactory = liveFileRecognizer,
    beforeHooks: (FileRecognitionOutput, inout RecognitionReport) throws -> Void = { _, _ in }
  ) async throws -> FileRecognitionOutput {
    try Task.checkCancellation()
    let started = ProcessInfo.processInfo.systemUptime
    let duration = try await AudioFileReader.inspectDuration(url)
    report.input.duration = duration
    let loadStarted = ProcessInfo.processInfo.systemUptime
    let recognizer = try await makeRecognizer(&report)
    try Task.checkCancellation()
    report.timings["model_load"] = .seconds(ProcessInfo.processInfo.systemUptime - loadStarted)
    let output = try await transcribeFile(url, with: recognizer, report: &report)
    try Task.checkCancellation()
    report.timings["total"] = .seconds(ProcessInfo.processInfo.systemUptime - started)
    try beforeHooks(output, &report)
    await announceFile(output, source: url.lastPathComponent, duration: duration, hooks: hooks)
    return output
  }

  private static func printError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
  }

  private static func write(_ report: RecognitionReport, to path: String) throws {
    try report.data().write(to: URL(fileURLWithPath: path), options: .atomic)
  }

  static func loadModels(
    into recognizer: RecognitionService, report: inout RecognitionReport, mode: RecognitionMode
  ) async throws {
    var loaded: Set<ManagedModel> = []
    var failures: [String] = []
    let setup = ModelSetup(environment: HuggingFaceModelEnvironment(recognizer: recognizer))
    await setup.restore(ManagedModel.recognition) { kind, event in
      switch event {
      case .loaded: loaded.insert(kind)
      case .invalidReceipt: failures.append("\(kind.title): the saved model files did not verify")
      case .failed(let error): failures.append("\(kind.title): \(L10n.error(error))")
      case .checking: break
      }
    }
    for kind in ManagedModel.recognition where !loaded.contains(kind) {
      let detail = failures.first { $0.hasPrefix(kind.title) } ?? "\(kind.title): not installed"
      throw RecognitionCommandError(
        "Model is not ready (\(detail)). Install it in the app settings; this tool never downloads."
      )
    }
    report.models = RecognitionProvenance.models(preset: mode == .file ? "fast128" : "fast32")
  }

  static func withoutOwner(
    _ profiles: [VoiceProfileMatcher.Profile], owner: [VoiceProfileMatcher.Profile]
  ) -> [VoiceProfileMatcher.Profile] {
    let labels = Set(owner.map(\.label))
    let vectors = owner.flatMap(\.vectors)
    return profiles.filter { profile in
      !labels.contains(profile.label)
        && !profile.vectors.contains { vector in vectors.contains(vector) }
    }
  }

  static func matchProfiles(
    folder: String, audio: URL, microphoneAudio: URL? = nil, ownerProfile: String? = nil,
    segments: [TranscriptSegment]
  ) throws -> SpeakerMatchReport {
    let profiles: [VoiceProfileMatcher.Profile]
    let candidates: VoiceProfileMatcher?
    do {
      let owner = try ownerProfile.map {
        try VoiceProfileFiles.load(
          directory: URL(fileURLWithPath: $0), modelID: VoiceProfileModel.id)
      }
      profiles = withoutOwner(
        try VoiceProfileFiles.load(
          directory: URL(fileURLWithPath: folder), modelID: VoiceProfileModel.id),
        owner: owner ?? [])
      candidates = profiles.isEmpty ? nil : try VoiceProfileMatcher(profiles: profiles)
    } catch {
      throw RecognitionCommandError(
        "--match-profiles: the folder does not hold valid profile files for the voice model (\(error))."
      )
    }
    guard let matcher = candidates else {
      return SpeakerMatchReport(
        outcome: .init(speakers: [], replies: []), segments: segments, settings: .init(),
        profiles: 0, modelID: VoiceProfileModel.id)
    }
    guard matcher.dimension == VoiceProfileModel.dimension else {
      throw RecognitionCommandError("--match-profiles: the profile vectors have the wrong size.")
    }
    let analyzer: VoiceSampleAnalyzer
    do { analyzer = try VoiceSampleAnalyzer.live() } catch {
      throw RecognitionCommandError(
        "--match-profiles needs the voice models: install them in Settings > Models (\(error))."
      )
    }
    let reader = try AudioFileReader(url: audio)
    let samples = PCM16.roundTrip(
      try reader.read(0..<reader.sampleCount, session: RecognitionSession()))
    let microphoneSamples = try microphoneAudio.map { url -> [Float] in
      let reader = try AudioFileReader(url: url)
      return PCM16.roundTrip(try reader.read(0..<reader.sampleCount, session: RecognitionSession()))
    }
    let voice = SpeakerTurnVoice(analyzer: analyzer)
    let outcome = try SpeakerProfileMatching.match(segments: segments, matcher: matcher) {
      let own = MicrophoneSpeakers.isMicrophone($0.speakerID, in: segments)
      return try voice.vector(
        samples: own ? microphoneSamples ?? [] : samples, start: $0.start, end: $0.end)
    }
    return SpeakerMatchReport(
      outcome: outcome, segments: segments, settings: matcher.settings,
      profiles: profiles.count, modelID: VoiceProfileModel.id)
  }

  @discardableResult
  private static func transcribeFile(
    _ url: URL, with recognizer: any FileRecognizing, report: inout RecognitionReport
  ) async throws -> FileRecognitionOutput {
    let stages = StageTimings()
    let began = ProcessInfo.processInfo.systemUptime
    let session = RecognitionSession()
    let output = try await withTaskCancellationHandler {
      try await recognizer.transcribeFile(
        url, session: session, identifySpeakers: true, compareChunks: true,
        update: { _, _, _ in },
        stage: { _ in stages.mark() })
    } onCancel: {
      session.cancel()
    }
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
    report.warnings += output.asrWarnings
    return output
  }

  @discardableResult
  private static func transcribeMeeting(
    _ url: URL, with recognizer: RecognitionService, report: inout RecognitionReport,
    options: RecognitionOptions
  ) async throws -> [TranscriptSegment] {
    let speechIntervals = options.speechIntervals
    let collector = MeetingTranscriptCollector()
    if let owner = try options.ownerProfile.map(ownerReference) {
      recognizer.ownerVoiceProvider.withLock { $0 = { owner } }
    }
    var systemPipeline: MeetingRecognitionPipeline?
    var ownVoicePipeline: MeetingRecognitionPipeline?
    let tracks = try await MeetingTracks.make(
      makeSystem: { update, failure, finalize in
        let created = try await recognizer.makePipeline(
          onUpdate: update, onFailure: failure, onFinalize: finalize)
        systemPipeline = created
        return created
      },
      makeOwnVoice: options.microphoneAudio == nil
        ? nil
        : { update, failure, finalize in
          let created = try await recognizer.makeOwnVoicePipeline(
            onUpdate: update, onFailure: failure,
            onFinalize: { result in
              collector.microphone = result
              finalize(result)
            })
          ownVoicePipeline = created as? MeetingRecognitionPipeline
          return created
        },
      onUpdate: { _, _ in },
      onFailure: { collector.failure = $0 },
      onFinalize: { collector.final = ($0, $1) },
      onOwnVoiceFailure: { _ in })
    guard let pipeline = systemPipeline else {
      throw RecognitionCommandError("The meeting pipeline was not created.")
    }
    let gateLog = WindowGateLog()
    if let speechIntervals {
      let gate = try SpeechIntervalGate.load(speechIntervals)
      await pipeline.installWindowGate { start, end in
        let decoded = gate.decodes(readStart: start, readEnd: end)
        gateLog.record(.init(readStart: start, readEnd: end, decoded: decoded))
        return decoded
      }
    }
    let ownVoiceDrain = ownVoicePipeline
    let ownVoicePath = options.microphoneAudio.map { URL(fileURLWithPath: $0).standardizedFileURL }
    let outcome = try await MeetingFileReplay.run(
      system: url, ownVoice: ownVoicePath, tracks: tracks,
      systemPace: { await pipeline.waitForDrain() },
      ownVoicePace: { await ownVoiceDrain?.waitForDrain() })
    let result = outcome.result
    report.timings["feed_and_decode"] = .seconds(outcome.feedSeconds)
    report.timings["finish_and_final_alignment"] = .seconds(outcome.finishSeconds)
    for key in ["asr", "diarization", "alignment_and_review"] {
      report.timings[key] = .notInstrumented
    }
    if speechIntervals != nil { report.windowGate = gateLog.decisions }
    report.warnings += try meetingWarnings(
      result: result, systemFailure: collector.failure, hasFinal: collector.final != nil,
      microphoneFailure: tracks.microphoneFailure)
    guard let final = collector.final else { return [] }
    fill(&report, segments: final.segments, audit: final.audit)
    if let microphone = collector.microphone {
      report.microphoneSpeakers = MicrophoneSpeakers.summary(
        of: microphone, ownerSimilarity: tracks.ownerSimilarity,
        system: final.segments.filter { $0.channel != OwnVoice.channel })
    }
    return final.segments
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

  private static func ownerReference(folder: String) throws -> OwnerVoiceReference {
    do {
      let profiles = try VoiceProfileFiles.load(
        directory: URL(fileURLWithPath: folder), modelID: VoiceProfileModel.id)
      let vectors = profiles.flatMap(\.vectors)
      guard vectors.allSatisfy({ $0.count == VoiceProfileModel.dimension }) else {
        throw RecognitionCommandError("--owner-profile: the profile vectors have the wrong size.")
      }
      return OwnerVoiceReference(
        vectors: vectors, makeVoice: { SpeakerTurnVoice(analyzer: try VoiceSampleAnalyzer.live()) })
    } catch let error as RecognitionCommandError {
      throw error
    } catch {
      throw RecognitionCommandError(
        "--owner-profile: the folder does not hold valid profile files for the voice model (\(error))."
      )
    }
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
