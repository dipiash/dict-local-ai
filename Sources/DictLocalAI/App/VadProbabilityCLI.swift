import AVFoundation
import CoreML
import Darwin
import DictCore
import Foundation

struct VadProbabilityOptions: Equatable {
  let input: String
  let modelDirectory: String
  let output: String
  var computeUnits = "cpuOnly"
  var chunkSamples = 0
  var stateEvery = 0
}

enum VadProbabilityCommand: Equatable {
  case help
  case run(VadProbabilityOptions)
  case invalid(String)
}

enum VadProbabilityArguments {
  static let flag = "--vad-probabilities"
  static let units = ["cpuOnly", "cpuAndGPU", "cpuAndNeuralEngine", "all"]
  static let usage = """
    Usage: DictLocalAI --vad-probabilities <16 kHz mono wav> --vad-model <folder with silero_vad_v63.mlmodelc>
                       --report-json <json-file> [--compute-units cpuOnly|cpuAndGPU|cpuAndNeuralEngine|all]
                       [--chunk-samples N] [--state-every N]
           DictLocalAI --vad-probabilities --help

    Benchmark only. Writes the probability of every 32 ms frame and the recurrent state. Exit codes: 0 success,
    1 processing error, 2 wrong arguments.
    """

  static func parse(_ arguments: [String]) -> VadProbabilityCommand? {
    guard let index = arguments.firstIndex(of: flag) else { return nil }
    var rest = Array(arguments[(index + 1)...])
    if rest.contains("--help") { return .help }
    var input: String?
    var values: [String: String] = [:]
    let known = [
      "--vad-model", "--report-json", "--compute-units", "--chunk-samples", "--state-every",
    ]
    while !rest.isEmpty {
      let item = rest.removeFirst()
      if known.contains(item) {
        guard let value = rest.first, !value.hasPrefix("--") else {
          return .invalid("Missing value for \(item).")
        }
        rest.removeFirst()
        values[item] = value
      } else if item.hasPrefix("--") {
        return .invalid("Unknown option \(item).")
      } else {
        guard input == nil else { return .invalid("Only one input file is allowed.") }
        input = item
      }
    }
    guard let input else { return .invalid("The audio file is missing.") }
    guard let model = values["--vad-model"] else { return .invalid("--vad-model is required.") }
    guard let output = values["--report-json"] else {
      return .invalid("--report-json is required.")
    }
    var options = VadProbabilityOptions(input: input, modelDirectory: model, output: output)
    if let units = values["--compute-units"] {
      guard Self.units.contains(units) else { return .invalid("Unknown compute units \(units).") }
      options.computeUnits = units
    }
    for (name, assign) in [
      ("--chunk-samples", { options.chunkSamples = $0 }),
      ("--state-every", { options.stateEvery = $0 }),
    ] as [(String, (Int) -> Void)] {
      guard let text = values[name] else { continue }
      guard let number = Int(text), number >= 0 else {
        return .invalid("\(name) must be a whole number of 0 or more.")
      }
      assign(number)
    }
    return .run(options)
  }
}

struct VadProbabilityReport: Encodable {
  struct Checkpoint: Encodable {
    var frames: Int
    var h: [Float]
    var c: [Float]
  }
  var audio: String
  var samples: Int
  var samplesSum: Double
  var frames: Int
  var probabilities: [Float]
  var checkpoints: [Checkpoint]
  var finalState: Checkpoint
  var computeUnits: String
  var chunkSamples: Int
  var appendCalls: Int
  var appendMinSamples: Int
  var appendMaxSamples: Int
  var readSeconds: Double
  var loadSeconds: Double
  var vadSeconds: Double
  var residentBytesBeforeLoad: UInt64
  var residentBytesAfter: UInt64
  var peakResidentBytes: UInt64
}

enum VadProbabilityRunner {
  static func start(_ command: VadProbabilityCommand) -> Never {
    switch command {
    case .help:
      print(VadProbabilityArguments.usage)
      exit(0)
    case .invalid(let message):
      FileHandle.standardError.write(Data("\(message)\n\n\(VadProbabilityArguments.usage)\n".utf8))
      exit(2)
    case .run(let options):
      do {
        try execute(options)
        exit(0)
      } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(1)
      }
    }
  }

  static func computeUnits(_ name: String) -> MLComputeUnits {
    switch name {
    case "cpuAndGPU": return .cpuAndGPU
    case "cpuAndNeuralEngine": return .cpuAndNeuralEngine
    case "all": return .all
    default: return .cpuOnly
    }
  }

  static func execute(_ options: VadProbabilityOptions) throws {
    if let problem = VadOutputPath.problem(options.output, root: VadOutputPath.defaultRoot) {
      throw VadProbabilityError(problem)
    }
    let file = try openAudio(options.input)
    let piece =
      options.chunkSamples > 0
      ? options.chunkSamples
      : (options.stateEvery > 0 ? options.stateEvery * SileroSpeechStream.frameSamples : 0)
    var readSeconds = 0.0
    var whole: [Float] = []
    if piece == 0 {
      let began = ProcessInfo.processInfo.systemUptime
      whole = try readPiece(file, count: Int(file.length))
      readSeconds += ProcessInfo.processInfo.systemUptime - began
    }
    let residentBefore = residentBytes()
    let loadStarted = ProcessInfo.processInfo.systemUptime
    let model = try SileroCoreMLModel(
      modelDirectory: URL(fileURLWithPath: options.modelDirectory),
      computeUnits: computeUnits(options.computeUnits))
    let loadSeconds = ProcessInfo.processInfo.systemUptime - loadStarted
    var stream = SileroSpeechStream(model: model)
    var probabilities: [Float] = []
    var checkpoints: [VadProbabilityReport.Checkpoint] = []
    var recorded = 0
    var vadSeconds = 0.0
    var sum = 0.0
    var total = 0
    var appendCalls = 0
    var appendMin = Int.max
    var appendMax = 0
    while total < Int(file.length) {
      let samples: [Float]
      if piece == 0 {
        samples = whole
      } else {
        let began = ProcessInfo.processInfo.systemUptime
        samples = try readPiece(file, count: min(piece, Int(file.length) - total))
        readSeconds += ProcessInfo.processInfo.systemUptime - began
      }
      if samples.isEmpty { break }
      sum += samples.reduce(0.0) { $0 + Double($1) }
      total += samples.count
      appendCalls += 1
      appendMin = min(appendMin, samples.count)
      appendMax = max(appendMax, samples.count)
      let began = ProcessInfo.processInfo.systemUptime
      probabilities += try stream.append(samples)
      if options.stateEvery > 0, stream.frameCount - recorded >= options.stateEvery {
        checkpoints.append(.init(frames: stream.frameCount, h: stream.state.h, c: stream.state.c))
        recorded = stream.frameCount
      }
      vadSeconds += ProcessInfo.processInfo.systemUptime - began
    }
    let finishing = ProcessInfo.processInfo.systemUptime
    probabilities += try stream.finish()
    vadSeconds += ProcessInfo.processInfo.systemUptime - finishing
    let report = VadProbabilityReport(
      audio: URL(fileURLWithPath: options.input).lastPathComponent, samples: total,
      samplesSum: sum, frames: probabilities.count,
      probabilities: probabilities, checkpoints: checkpoints,
      finalState: .init(frames: stream.frameCount, h: stream.state.h, c: stream.state.c),
      computeUnits: options.computeUnits, chunkSamples: options.chunkSamples,
      appendCalls: appendCalls, appendMinSamples: appendCalls == 0 ? 0 : appendMin,
      appendMaxSamples: appendMax, readSeconds: readSeconds, loadSeconds: loadSeconds,
      vadSeconds: vadSeconds,
      residentBytesBeforeLoad: residentBefore, residentBytesAfter: residentBytes(),
      peakResidentBytes: peakResidentBytes())
    try JSONEncoder().encode(report).write(to: URL(fileURLWithPath: options.output))
  }

  private static func openAudio(_ path: String) throws -> AVAudioFile {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1 else {
      throw VadProbabilityError("Expected 16 kHz mono audio.")
    }
    return file
  }

  private static func readPiece(_ file: AVAudioFile, count: Int) throws -> [Float] {
    guard count > 0,
      let buffer = AVAudioPCMBuffer(
        pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count))
    else { return [] }
    try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
    guard let channel = buffer.floatChannelData?[0] else {
      throw VadProbabilityError("The file has no float samples.")
    }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }

  private static func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
      MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    return status == KERN_SUCCESS ? info.resident_size : 0
  }

  private static func peakResidentBytes() -> UInt64 {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return UInt64(usage.ru_maxrss)
  }
}

struct VadProbabilityError: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

enum VadOutputPath {
  static var defaultRoot: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Caches/dict-local-ai")
  }

  static func problem(_ path: String, root: URL) -> String? {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
      !isLink(root)
    else { return "\(root.path) is not a real directory." }
    let target = URL(fileURLWithPath: path).standardizedFileURL
    let rootParts = root.standardizedFileURL.pathComponents
    let parts = target.pathComponents
    guard parts.count > rootParts.count, Array(parts.prefix(rootParts.count)) == rootParts else {
      return "\(target.path) is outside \(root.path)."
    }
    var current = root.standardizedFileURL
    for part in parts.dropFirst(rootParts.count) {
      current.appendPathComponent(part)
      if isLink(current) { return "\(current.path) is a symlink." }
    }
    return nil
  }

  private static func isLink(_ url: URL) -> Bool {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
  }
}
