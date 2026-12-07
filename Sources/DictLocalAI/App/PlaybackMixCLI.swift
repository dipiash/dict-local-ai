import DictCore
import Foundation

struct PlaybackMixOptions: Equatable {
  let system: String
  let microphone: String
  let report: String
  let output: String

  static func parse(_ arguments: [String]) -> RecognitionCommand {
    var rest = arguments
    var system: String?
    var microphone: String?
    var report: String?
    var output: String?
    while !rest.isEmpty {
      let item = rest.removeFirst()
      switch item {
      case "--microphone-audio", "--report-json", "--output-audio":
        guard let value = rest.first, !value.hasPrefix("--") else {
          return .invalid("Missing value for \(item).")
        }
        rest.removeFirst()
        switch item {
        case "--microphone-audio": microphone = value
        case "--report-json": report = value
        default: output = value
        }
      default:
        if item.hasPrefix("--") { return .invalid("Unknown option \(item).") }
        guard system == nil else { return .invalid("Only one system audio file is allowed.") }
        system = item
      }
    }
    guard let system else { return .invalid("The system audio file is missing.") }
    guard let microphone else { return .invalid("--microphone-audio is required.") }
    guard let report else { return .invalid("--report-json is required.") }
    guard let output else { return .invalid("--output-audio is required.") }
    return .mixPlayback(
      PlaybackMixOptions(system: system, microphone: microphone, report: report, output: output))
  }
}

private struct ReportedSegments: Decodable {
  struct Segment: Decodable {
    let start: Double
    let end: Double
    let speaker: String?
    let channel: String?
  }
  let segments: [Segment]
}

enum PlaybackMixRunner {
  struct Summary: Equatable {
    var duration: Double
    var microphoneSeconds: Double
    var intervals: Int
  }

  static func summary(intervals: [ClosedRange<Double>], duration: Double) -> Summary {
    Summary(
      duration: duration,
      microphoneSeconds: intervals.reduce(0) { $0 + $1.upperBound - $1.lowerBound },
      intervals: intervals.count)
  }

  static func run(_ options: PlaybackMixOptions) async -> Int32 {
    func fail(_ message: String, _ status: Int32) -> Int32 {
      FileHandle.standardError.write(Data("error: \(message)\n".utf8))
      return status
    }
    let system = URL(fileURLWithPath: options.system).standardizedFileURL
    let microphone = URL(fileURLWithPath: options.microphone).standardizedFileURL
    for url in [system, microphone] where !FileManager.default.fileExists(atPath: url.path) {
      return fail("Input file not found: \(url.path)", RecognitionExitStatus.arguments)
    }
    do {
      let started = ProcessInfo.processInfo.systemUptime
      let reported = try JSONDecoder().decode(
        ReportedSegments.self,
        from: Data(contentsOf: URL(fileURLWithPath: options.report)))
      let segments = reported.segments.map {
        TranscriptSegment(
          start: $0.start, end: $0.end, text: "", speakerID: $0.speaker, channel: $0.channel)
      }
      let duration = try AudioFileReader(url: system).duration
      let intervals = MicrophonePlayback.intervals(segments: segments, duration: duration)
      let makeStarted = ProcessInfo.processInfo.systemUptime
      let mix = try await MeetingAudioMix.make(
        system: system, microphone: microphone, intervals: intervals)
      let made = ProcessInfo.processInfo.systemUptime - makeStarted
      try await mix.export(to: URL(fileURLWithPath: options.output))
      let result = summary(intervals: mix.intervals, duration: mix.duration)
      let seconds = ProcessInfo.processInfo.systemUptime - started
      print(
        String(
          format:
            "duration_seconds=%.1f microphone_intervals=%d microphone_heard_seconds=%.1f microphone_muted_seconds=%.1f make_seconds=%.3f prepare_seconds=%.2f",
          result.duration, result.intervals, result.microphoneSeconds,
          result.duration - result.microphoneSeconds, made, seconds))
      return RecognitionExitStatus.success
    } catch let rejected as MeetingAudioMix.Rejected {
      return fail(rejected.message, RecognitionExitStatus.arguments)
    } catch {
      return fail(L10n.error(error), RecognitionExitStatus.processing)
    }
  }
}
