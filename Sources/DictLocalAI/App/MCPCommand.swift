import Darwin
import DictApplication
import DictCore
import Foundation

enum MCPArguments {
  static let flag = "--mcp"
  static let usage = """
    Usage: DictLocalAI --mcp
    Runs a local MCP server over stdin and stdout (JSON-RPC, one message per line). It opens no port.
    Access is off until you turn on Settings > MCP > Allow MCP clients.
    """

  static func isRequested(_ arguments: [String]) -> Bool { arguments.contains(flag) }
  static func isValid(_ arguments: [String]) -> Bool { arguments == [flag] }
}

@MainActor
enum MCPLiveBackend {
  private static let fixedFailures: [String: String] = [
    "audio.the-file-contains-no-audio": "The file contains no audio.",
    "audio.choose-a-recording-no-longer": "Choose a recording no longer than three hours.",
    "audio.could-not-decode-the-audio": "Could not decode the audio file.",
    "audio.could-not-prepare-the-audio": "Could not prepare the audio format.",
    "audio.could-not-read-the-video": "Unable to read this video. The file may be corrupted.",
    "audio.decoding-stopped-before-the-end":
      "Decoding stopped before the end of the audio segment.",
    "audio.the-video-has-no-sound": "This video contains no audio.",
    "audio.the-video-is-protected": "Protected videos cannot be transcribed.",
  ]
  static let modelsNotReady =
    "The speech models are not ready. Install them in Dict Local AI Settings > Models."
  private static let modelFailures: Set<String> = [
    "recognition.the-speech-recognition-model-is", "recognition.parakeet-ultra-is-not-installed",
    "recognition.parakeet-is-not-ready", "recognition.nemotron-3-fast32-is-not",
    "recognition.nemotron-3-fast128-is-not",
  ]

  static func safeError(_ error: Error) -> Error {
    switch error {
    case is CancellationError, is MCPToolError: return error
    case let failure as AppFailure:
      if let message = fixedFailures[failure.key] {
        return MCPToolError(code: .failed, message: message)
      }
      if modelFailures.contains(failure.key) {
        return MCPToolError(code: .failed, message: modelsNotReady)
      }
    default: break
    }
    return MCPToolError(code: .failed, message: "The file could not be read or recognized.")
  }

  static func make(
    directory: URL = Paths.data, hooks: HookService = RecognitionCommandRunner.liveHooks(),
    makeRecognizer: @escaping RecognitionCommandRunner.FileRecognizerFactory =
      RecognitionCommandRunner.liveFileRecognizer,
    isEnabled: @escaping () -> Bool = { PreferencesFactory.make().mcpEnabled }
  ) -> MCPBackend {
    let safeRecognizer: RecognitionCommandRunner.FileRecognizerFactory = { report in
      do { return try await makeRecognizer(&report) } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw MCPToolError(code: .failed, message: modelsNotReady)
      }
    }
    return MCPBackend(
      isEnabled: isEnabled,
      status: {
        .init(
          version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "unknown",
          modelsReady: ManagedModel.recognition.allSatisfy { HuggingFaceModels.read($0) != nil },
          mcpEnabled: isEnabled())
      },
      transcribeFile: { path in
        guard path.hasPrefix("/") else {
          throw MCPToolError(code: .badArguments, message: "The path must be absolute.")
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder),
          !isFolder.boolValue
        else { throw MCPToolError(code: .failed, message: "The file does not exist.") }
        guard let lock = MCPExecutionLock.acquire(in: directory) else { throw MCPToolError.busy }
        defer { MCPExecutionLock.release(lock) }
        var report = RecognitionReport(
          mode: RecognitionMode.file.rawValue, input: .init(path: url.path, duration: nil))
        do {
          let output = try await RecognitionCommandRunner.runFile(
            url, report: &report, hooks: hooks, makeRecognizer: safeRecognizer)
          let segments = report.segments.map {
            MCPTranscription.Segment(
              start: $0.start, end: $0.end, speaker: $0.speaker, text: $0.text,
              channel: $0.channel)
          }
          return MCPTranscription(
            text: segments.map(\.text).joined(separator: " "),
            duration: report.input.duration ?? 0, segments: segments,
            warnings: output.asrWarnings,
            failed: RecognitionCommandRunner.speakerSearchFailed(output))
        } catch {
          throw safeError(error)
        }
      })
  }
}

@MainActor
enum MCPCommandRunner {
  static func start() -> Never {
    guard MCPArguments.isValid(Array(CommandLine.arguments.dropFirst())) else {
      FileHandle.standardError.write(Data("\(MCPArguments.usage)\n".utf8))
      exit(RecognitionExitStatus.arguments)
    }
    let protocolOutput = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: false)
    dup2(STDERR_FILENO, STDOUT_FILENO)
    let server = MCPServer(
      backend: MCPLiveBackend.make(),
      log: { DiagnosticLog.shared.event("mcp", $0, $1) })
    DiagnosticLog.shared.event("mcp", "start")
    let slots = DispatchSemaphore(value: MCPServer.maximumInFlight)
    let lines = AsyncStream<MCPLineSplitter.Item> { continuation in
      Thread.detachNewThread {
        var splitter = MCPLineSplitter()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
          let count = read(STDIN_FILENO, &buffer, buffer.count)
          if count <= 0 { break }
          for item in splitter.feed(Data(buffer[0..<count])) {
            slots.wait()
            continuation.yield(item)
          }
        }
        continuation.finish()
      }
    }
    Task { @MainActor in
      await server.serve(
        lines, write: { try? protocolOutput.write(contentsOf: Data(($0 + "\n").utf8)) },
        release: { slots.signal() })
      DiagnosticLog.shared.event("mcp", "stop")
      exit(RecognitionExitStatus.success)
    }
    dispatchMain()
  }
}
