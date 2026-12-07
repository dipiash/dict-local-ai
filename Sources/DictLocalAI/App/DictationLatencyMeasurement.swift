import DictApplication
import DictCore
import Foundation

@MainActor
enum DictationLatencyMeasurement {
  private static let warmupRuns = 2
  private static let tickSamples = 3_200
  private static let rightContext = Double(AudioWindow.contextSamples) / 16_000

  enum Stop: Equatable {
    case at(Double)
    case inPass(after: Double, delayMs: Int)
  }

  struct Scenario {
    let name: String
    let stop: Stop
    var long = false
  }

  static let scenarios = [
    Scenario(name: "stop_at_5s", stop: .at(5)),
    Scenario(name: "stop_at_9.3s", stop: .at(9.3)),
    Scenario(name: "stop_at_13.7s", stop: .at(13.7)),
    Scenario(name: "stop_at_end", stop: .at(.infinity)),
    Scenario(name: "stop_in_pass_10ms", stop: .inPass(after: 13, delayMs: 10)),
    Scenario(name: "stop_in_pass_40ms", stop: .inPass(after: 13, delayMs: 40)),
  ]
  static let longScenario = Scenario(name: "long_recording", stop: .at(.infinity), long: true)

  struct Run: Encodable {
    var scenario: String
    var preview: Bool
    var latencySeconds: Double
    var passAtStop: String
    var windows: Int
    var expectedWindows: Int
    var maxWindowLagSeconds: Double?
    var lagGrowthSeconds: Double?
    var windowLagsSeconds: [Double]
    var textBytes: Int
  }

  struct Summary: Encodable {
    var median: Double
    var minimum: Double
    var maximum: Double
    var mean: Double
    var standardDeviation: Double
    init(_ value: LatencySummary) {
      median = value.median
      minimum = value.minimum
      maximum = value.maximum
      mean = value.mean
      standardDeviation = value.standardDeviation
    }
  }

  struct Group: Encodable {
    var scenario: String
    var latencyOff: Summary?
    var latencyOn: Summary?
    var latencyMedianRatio: Double?
    var windowLagOff: Summary?
    var windowLagOn: Summary?
    var lagGrowthOff: Summary?
    var lagGrowthOn: Summary?
    var passesInDecoder: Int
    var previewRuns: Int
    var worstAddedSeconds: Double?
  }

  struct Report: Encodable {
    var audioSeconds: Double
    var longAudioSeconds: Double?
    var runsPerVariantPerScenario: Int
    var longRunsPerVariant: Int
    var warmupRuns: Int
    var scenarios: [Group]
    var long: Group?
    var pooled: Group
    var recommendation: String
    var finalTextIdentical: Bool
    var windowCountsMatch: Bool
    var runs: [Run]
  }

  private final class Collector {
    var segments: [TranscriptSegment] = []
    var deliveries: [(time: Double, end: Double)] = []
    var failure: Error?
  }

  final class BlockReader {
    private let reader: AudioFileReader
    private var block: [Float] = []
    private var start = 0
    let sampleCount: Int
    init(_ reader: AudioFileReader) {
      self.reader = reader
      sampleCount = reader.sampleCount
    }
    func chunk(at position: Int, count: Int) throws -> [Float] {
      let end = min(position + count, sampleCount)
      if position < start || position >= start + block.count || end > start + block.count {
        start = position
        block = PCM16.roundTrip(
          try reader.read(
            position..<min(position + Self.span, sampleCount), session: RecognitionSession()))
      }
      return Array(block[(position - start)..<(end - start)])
    }
    private static let span = 60 * AudioWindow.sampleRate
  }

  static func run(
    audio: String, runs: Int, output: String, longAudio: String?, longRuns: Int
  ) async -> Int32 {
    let url = URL(fileURLWithPath: audio).standardizedFileURL
    let longURL = longAudio.map { URL(fileURLWithPath: $0).standardizedFileURL }
    for item in [url] + (longURL.map { [$0] } ?? [])
    where !FileManager.default.fileExists(atPath: item.path) {
      FileHandle.standardError.write(Data("error: Input file not found: \(item.path)\n".utf8))
      return RecognitionExitStatus.arguments
    }
    do {
      let reader = BlockReader(try AudioFileReader(url: url))
      let longReader = try longURL.map { BlockReader(try AudioFileReader(url: $0)) }
      let duration = Double(reader.sampleCount) / 16_000
      let recognizer = RecognitionService()
      var models = RecognitionReport(
        mode: "dictation", input: .init(path: url.path, duration: duration))
      try await RecognitionCommandRunner.loadModels(
        into: recognizer, report: &models, mode: .file)
      for _ in 0..<warmupRuns {
        _ = try await once(reader, recognizer, preview: false, stop: .at(12))
      }
      var results: [Run] = []
      var firstText: [String: [UInt8]] = [:]
      var identical = true
      var countsMatch = true
      var plan = scenarios.map { ($0, reader, runs) }
      if let longReader { plan.append((longScenario, longReader, longRuns)) }
      for (scenario, source, count) in plan {
        for index in 0..<count {
          for preview in index % 2 == 0 ? [false, true] : [true, false] {
            let result = try await once(source, recognizer, preview: preview, stop: scenario.stop)
            if let first = firstText[scenario.name] {
              if first != result.bytes { identical = false }
            } else {
              firstText[scenario.name] = result.bytes
            }
            if result.lags.count != result.expectedWindows { countsMatch = false }
            results.append(
              Run(
                scenario: scenario.name, preview: preview, latencySeconds: result.latency,
                passAtStop: result.pass, windows: result.lags.count,
                expectedWindows: result.expectedWindows, maxWindowLagSeconds: result.lags.max(),
                lagGrowthSeconds: LagTrend.growth(of: result.lags),
                windowLagsSeconds: scenario.long ? result.lags : [], textBytes: result.bytes.count))
            print(
              String(
                format: "%@ run %d preview=%@ latency=%.3fs windows=%d/%d maxlag=%.3fs pass=%@",
                scenario.name, index + 1, preview ? "on" : "off", result.latency,
                result.lags.count, result.expectedWindows, result.lags.max() ?? 0, result.pass))
          }
        }
      }
      let perScenario = scenarios.map { scenario in
        group(scenario.name, results.filter { $0.scenario == scenario.name })
      }
      let shortRuns = results.filter { $0.scenario != longScenario.name }
      let pooled = group("pooled", shortRuns)
      let long =
        longReader == nil
        ? nil : group(longScenario.name, results.filter { $0.scenario == longScenario.name })
      let valid = identical && countsMatch
      let verdict = LivePreviewDefault.verdict(
        short: comparison(pooled), long: long.flatMap(comparison),
        growthWithout: long?.lagGrowthOff?.median, growthWith: long?.lagGrowthOn?.median,
        textsIdentical: identical, windowCountsMatch: countsMatch)
      let report = Report(
        audioSeconds: duration,
        longAudioSeconds: longReader.map { Double($0.sampleCount) / 16_000 },
        runsPerVariantPerScenario: runs, longRunsPerVariant: longReader == nil ? 0 : longRuns,
        warmupRuns: warmupRuns, scenarios: perScenario, long: long, pooled: pooled,
        recommendation: verdict.rawValue, finalTextIdentical: identical,
        windowCountsMatch: countsMatch, runs: results)
      let encoder = JSONEncoder()
      encoder.keyEncodingStrategy = .convertToSnakeCase
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(report).write(to: URL(fileURLWithPath: output), options: .atomic)
      print(table(report))
      return valid ? RecognitionExitStatus.success : RecognitionExitStatus.processing
    } catch {
      FileHandle.standardError.write(Data("error: \(L10n.error(error))\n".utf8))
      return RecognitionExitStatus.processing
    }
  }

  private static func comparison(_ group: Group) -> LivePreviewDefault.Comparison? {
    guard let off = group.latencyOff, let on = group.latencyOn, let lagOff = group.windowLagOff,
      let lagOn = group.windowLagOn
    else { return nil }
    return .init(
      medianWithout: off.median, medianWith: on.median, lagWithout: lagOff.median,
      lagWith: lagOn.median, lagSpread: lagOff.standardDeviation)
  }

  private static func group(_ name: String, _ runs: [Run]) -> Group {
    func summary(_ on: Bool, _ value: (Run) -> Double?) -> LatencySummary? {
      LatencySummary(runs.filter { $0.preview == on }.compactMap(value))
    }
    let off = summary(false, \.latencySeconds)
    let on = summary(true, \.latencySeconds)
    let decoding = runs.filter { $0.preview && $0.passAtStop == PreviewPassState.decoding.rawValue }
    return Group(
      scenario: name, latencyOff: off.map(Summary.init), latencyOn: on.map(Summary.init),
      latencyMedianRatio: off.flatMap { off in on.map { $0.median / off.median } },
      windowLagOff: summary(false, \.maxWindowLagSeconds).map(Summary.init),
      windowLagOn: summary(true, \.maxWindowLagSeconds).map(Summary.init),
      lagGrowthOff: summary(false, \.lagGrowthSeconds).map(Summary.init),
      lagGrowthOn: summary(true, \.lagGrowthSeconds).map(Summary.init),
      passesInDecoder: decoding.count, previewRuns: runs.filter(\.preview).count,
      worstAddedSeconds: off.flatMap { off in
        decoding.map(\.latencySeconds).max().map { $0 - off.median }
      })
  }

  private static func table(_ report: Report) -> String {
    func cell(_ value: Summary?) -> String {
      guard let value else { return "-" }
      return String(
        format: "%.3f (%.3f-%.3f, sd %.3f)", value.median, value.minimum, value.maximum,
        value.standardDeviation)
    }
    var lines = [
      "seconds, median (min-max, sd); \(report.runsPerVariantPerScenario) runs per variant and scenario",
      "scenario | stop->text off | stop->text on | on/off | window lag off | window lag on"
        + " | lag growth off | lag growth on | in decoder at stop | worst added",
    ]
    for group in report.scenarios + [report.long, report.pooled].compactMap({ $0 }) {
      lines.append(
        "\(group.scenario) | \(cell(group.latencyOff)) | \(cell(group.latencyOn)) | "
          + "\(group.latencyMedianRatio.map { String(format: "%.3f", $0) } ?? "-") | "
          + "\(cell(group.windowLagOff)) | \(cell(group.windowLagOn)) | "
          + "\(cell(group.lagGrowthOff)) | \(cell(group.lagGrowthOn)) | "
          + "\(group.passesInDecoder)/\(group.previewRuns) | "
          + "\(group.worstAddedSeconds.map { String(format: "%.3f", $0) } ?? "-")")
    }
    lines.append(
      "recommendation: \(report.recommendation)"
        + "  final text identical: \(report.finalTextIdentical)"
        + "  window counts match: \(report.windowCountsMatch)")
    return lines.joined(separator: "\n")
  }

  private static func once(
    _ reader: BlockReader, _ recognizer: RecognitionService, preview: Bool, stop: Stop
  ) async throws -> (
    bytes: [UInt8], latency: Double, lags: [Double], expectedWindows: Int, pass: String
  ) {
    let collector = Collector()
    let engine = try await recognizer.makeDictationPipeline(
      onUpdate: { segments, end in
        collector.segments.append(contentsOf: segments)
        collector.deliveries.append((ProcessInfo.processInfo.systemUptime, end))
      },
      onFailure: { collector.failure = $0 })
    let began = ProcessInfo.processInfo.systemUptime
    var cadence = LivePreviewCadence()
    var limit = reader.sampleCount
    if case .at(let seconds) = stop, seconds.isFinite {
      limit = min(limit, Int(seconds * 16_000))
    }
    var sent = 0
    var tick = 0
    var delayMs = 0
    while sent < limit {
      tick += 1
      let target = began + Double(tick) * Double(tickSamples) / 16_000
      let wait = target - ProcessInfo.processInfo.systemUptime
      if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
      let chunk = try reader.chunk(at: sent, count: min(tickSamples, limit - sent))
      engine.append(samples: chunk, at: Double(sent) / 16_000)
      sent += chunk.count
      if case .inPass(let after, let delay) = stop, Double(sent) / 16_000 >= after {
        if preview { engine.requestPreview { _, _ in } }
        delayMs = delay
        break
      }
      if preview, cadence.due(at: ProcessInfo.processInfo.systemUptime) {
        engine.requestPreview { _, _ in }
      }
    }
    if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
    let stopped = ProcessInfo.processInfo.systemUptime
    let pass = preview ? engine.cancelPreview().rawValue : "off"
    let result: Result<Void, Error> = await withCheckedContinuation { continuation in
      engine.finish { continuation.resume(returning: $0) }
    }
    try result.get()
    if let failure = collector.failure { throw failure }
    var transcript = FileTranscript(
      source: L10n.text("menu.dictation-label"), duration: Double(sent) / 16_000)
    transcript.segments = collector.segments
    let text =
      DictationCompletion(transcript: transcript, duration: transcript.duration)?.text ?? ""
    let latency = ProcessInfo.processInfo.systemUptime - stopped
    let ready =
      sent >= AudioWindow.contextSamples
      ? (sent - AudioWindow.contextSamples) / AudioWindow.chunkSamples : 0
    let lags = collector.deliveries.prefix(ready).map { $0.time - (began + $0.end + rightContext) }
    return (Array(text.utf8), latency, Array(lags), ready, pass)
  }
}
