import DictCore
import Foundation

enum ReidentifyHistoryCommand: Equatable {
  case help
  case run(dryRun: Bool)
  case invalid(String)
}

enum ReidentifyHistoryArguments {
  static let flag = "--reidentify-history"
  static let usage = """
    Usage: DictLocalAI --reidentify-history [--dry-run]
           DictLocalAI --reidentify-history --help

    Test mode. Needs DICT_DATA_DIR and DICT_LOG_DIR inside the temporary folder and the voice models. Replaces the automatic
    speaker links of the saved history by a new match with the stored profiles; manual links stay, and a person
    rejected for a speaker is not offered for it. Only records with their audio are used. Prints
    `changes=<number>`; with --dry-run nothing is written and the number is what a run would change.
    Exit codes: 0 success, 1 processing error, 2 wrong arguments or not a test data folder.
    """

  static func parse(_ arguments: [String]) -> ReidentifyHistoryCommand? {
    guard let index = arguments.firstIndex(of: flag) else { return nil }
    let rest = Array(arguments[(index + 1)...])
    if rest.contains("--help") { return .help }
    if let unknown = rest.first(where: { $0 != "--dry-run" }) {
      return .invalid(
        unknown.hasPrefix("--") ? "Unknown option \(unknown)." : "Unexpected \(unknown).")
    }
    return .run(dryRun: !rest.isEmpty)
  }

  static func isTestDataFolder(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    temporaryDirectory: URL = FileManager.default.temporaryDirectory
  ) -> Bool {
    guard let data = ApplicationDataLocation.override(environment: environment),
      let logPath = environment["DICT_LOG_DIR"], !logPath.isEmpty
    else { return false }
    let logs = URL(fileURLWithPath: logPath, isDirectory: true).standardizedFileURL
    let root = temporaryDirectory.resolvingSymlinksInPath().path + "/"
    return [data, logs].allSatisfy { folder in
      folder.resolvingSymlinksInPath().path.hasPrefix(root) && !holdsLink(folder)
    }
  }

  private static func holdsLink(_ folder: URL) -> Bool {
    guard
      let entries = FileManager.default.enumerator(
        at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey])
    else { return false }
    for case let url as URL in entries
    where (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
      return true
    }
    return false
  }
}

enum ReidentifyHistoryRunner {
  static func start(_ command: ReidentifyHistoryCommand) -> Never {
    switch command {
    case .help:
      print(ReidentifyHistoryArguments.usage)
      exit(0)
    case .invalid(let message):
      fail("\(message)\n\n\(ReidentifyHistoryArguments.usage)", code: 2)
    case .run(let dryRun):
      guard ReidentifyHistoryArguments.isTestDataFolder() else {
        fail(
          "--reidentify-history needs DICT_DATA_DIR and DICT_LOG_DIR inside the temporary folder, without links.",
          code: 2)
      }
      do {
        let service = PeopleService.live()
        service.automaticNaming.withLock { $0 = automaticNaming() }
        let changes = try service.reidentifyHistory(
          analyzer: try VoiceSampleAnalyzer.live(), apply: !dryRun)
        print("changes=\(changes)")
        exit(0)
      } catch {
        let hint =
          (error as? VoiceSampleError) == .modelsMissing
          ? "the voice models are missing: install them in Settings > Models" : "\(type(of: error))"
        fail(hint, code: 1)
      }
    }
  }

  static func automaticNaming(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Bool {
    MainActor.assumeIsolated {
      PreferencesFactory.make(environment: environment).nameSpeakersAutomatically
    }
  }

  private static func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(code)
  }
}
