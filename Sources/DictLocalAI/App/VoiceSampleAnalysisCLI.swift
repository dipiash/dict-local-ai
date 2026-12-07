import DictCore
import DictSpeakerEmbedding
import Foundation

struct VoiceSampleAnalysisOptions: Equatable {
  let filesList: String
  var coverages: [Double] = [VoiceEnrollmentGate.Settings().minimumKeptSpeechShare]
}

enum VoiceSampleAnalysisCommand: Equatable {
  case help
  case run(VoiceSampleAnalysisOptions)
  case invalid(String)
}

enum VoiceSampleAnalysisArguments {
  static let flag = "--analyze-voice-samples"
  static let usage = """
    Usage: DictLocalAI --analyze-voice-samples --files-list <text file, one audio path per line>
                       [--coverage 0.8,0.85,0.9]
           DictLocalAI --analyze-voice-samples --help

    Benchmark only. Prints one JSON line per file: the speech mask, the window starts and the verdict for each
    coverage. The sample vector is printed only for a test run: DICT_TEST_EXPORT_VOICE_VECTORS=1 and a
    DICT_DATA_DIR inside the temporary folder.
    Exit codes: 0 success, 1 processing error (for example missing voice models), 2 wrong arguments.
    """

  static let exportFlag = "DICT_TEST_EXPORT_VOICE_VECTORS"

  static func exportsVectors(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    temporaryDirectory: URL = FileManager.default.temporaryDirectory
  ) -> Bool {
    guard environment[exportFlag] == "1",
      let data = ApplicationDataLocation.override(environment: environment)
    else { return false }
    let root = temporaryDirectory.resolvingSymlinksInPath().path
    return data.resolvingSymlinksInPath().path.hasPrefix(root + "/")
  }

  static func parse(_ arguments: [String]) -> VoiceSampleAnalysisCommand? {
    guard let index = arguments.firstIndex(of: flag) else { return nil }
    var rest = Array(arguments[(index + 1)...])
    if rest.contains("--help") { return .help }
    var values: [String: String] = [:]
    while !rest.isEmpty {
      let item = rest.removeFirst()
      guard ["--files-list", "--coverage"].contains(item) else {
        return .invalid(item.hasPrefix("--") ? "Unknown option \(item)." : "Unexpected \(item).")
      }
      guard let value = rest.first, !value.hasPrefix("--") else {
        return .invalid("Missing value for \(item).")
      }
      rest.removeFirst()
      values[item] = value
    }
    guard let list = values["--files-list"] else { return .invalid("--files-list is required.") }
    var options = VoiceSampleAnalysisOptions(filesList: list)
    if let text = values["--coverage"] {
      let numbers = text.split(separator: ",").map { Double($0) }
      guard !numbers.isEmpty, numbers.allSatisfy({ $0 != nil && (0...1).contains($0!) }) else {
        return .invalid("--coverage must be numbers from 0 to 1, separated by commas.")
      }
      options.coverages = numbers.compactMap { $0 }
    }
    return .run(options)
  }
}

private final class AnalysisMemo: @unchecked Sendable, SpeakerWindowEmbedding {
  let base: any SpeakerWindowEmbedding
  var modelName: String { base.modelName }
  private var vectors: [String: [Float]] = [:]
  init(base: any SpeakerWindowEmbedding) { self.base = base }

  func reset() {
    vectors = [:]
  }

  func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
    func key(_ window: SpeakerTurnRefiner.Window) -> String {
      "\(window.slot)|\(window.start)|\(window.end)"
    }
    let missing = windows.filter { vectors[key($0)] == nil }
    if !missing.isEmpty {
      for (window, vector) in zip(missing, try base.embeddings(samples: samples, windows: missing))
      {
        vectors[key(window)] = vector
      }
    }
    return windows.map { vectors[key($0)]! }
  }
}

enum VoiceSampleAnalysisRunner {
  static func start(_ command: VoiceSampleAnalysisCommand) -> Never {
    switch command {
    case .help:
      print(VoiceSampleAnalysisArguments.usage)
      exit(0)
    case .invalid(let message):
      FileHandle.standardError.write(
        Data("\(message)\n\n\(VoiceSampleAnalysisArguments.usage)\n".utf8))
      exit(2)
    case .run(let options):
      do {
        try execute(options)
        exit(0)
      } catch {
        let hint =
          (error as? VoiceSampleError) == .modelsMissing
          ? "the voice models are missing: install them in Settings > Models" : "\(error)"
        FileHandle.standardError.write(Data("error: \(hint)\n".utf8))
        exit(1)
      }
    }
  }

  private static func round(_ value: Double) -> Double { (value * 1e6).rounded() / 1e6 }

  static func execute(_ options: VoiceSampleAnalysisOptions) throws {
    let paths = try String(contentsOfFile: options.filesList, encoding: .utf8)
      .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    let live = try VoiceSampleAnalyzer.live()
    let memo = AnalysisMemo(base: live.embedder)
    let reader = AudioFileSampleReader()
    let withVectors = VoiceSampleAnalysisArguments.exportsVectors()
    let analyzers = options.coverages.map { coverage -> (Double, VoiceSampleAnalyzer) in
      var settings = VoiceEnrollmentGate.Settings()
      settings.minimumKeptSpeechShare = coverage
      return (
        coverage,
        VoiceSampleAnalyzer(
          gate: VoiceEnrollmentGate(
            modelID: VoiceProfileModel.id, dimension: VoiceProfileModel.dimension,
            settings: settings),
          frameModel: live.frameModel, embedder: memo)
      )
    }
    for path in paths {
      memo.reset()
      var line: [String: Any] = ["file": URL(fileURLWithPath: path).lastPathComponent]
      do {
        let source = try reader.source(at: URL(fileURLWithPath: path))
        var results: [String: Any] = [:]
        for (coverage, analyzer) in analyzers {
          let analysis = try analyzer.analyze(source: source)
          var entry: [String: Any] = [:]
          switch analysis.verdict {
          case .accepted(let accepted):
            entry["verdict"] = "accepted"
            if withVectors { entry["vector"] = accepted.vector.map { Double($0) } }
          case .refused(let code): entry["verdict"] = code.rawValue
          }
          if results.isEmpty {
            line["segments"] = analysis.segments.map { [round($0.start), round($0.end)] }
            line["windows"] = analysis.windowStarts
            line["trimmed"] = analysis.speechTrimmed
          }
          results["\(coverage)"] = entry
        }
        line["results"] = results
      } catch let error as VoiceSampleError {
        throw error
      } catch {
        line["error"] = "unreadable"
      }
      let data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
      FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
  }
}
