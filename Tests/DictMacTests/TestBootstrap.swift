import Foundation
import XCTest

@testable import DictLocalAI

nonisolated(unsafe) private var cleanupPath: String?

enum TestBootstrap {
  static func canonical(_ url: URL) -> String {
    var pending = url.path.split(separator: "/").map(String.init)
    var resolved: [String] = []
    var followedLinks = 0
    while !pending.isEmpty {
      let component = pending.removeFirst()
      if component == "." { continue }
      if component == ".." {
        _ = resolved.popLast()
        continue
      }
      let candidate = "/" + (resolved + [component]).joined(separator: "/")
      // Resolve links even when their destinations do not exist on a clean test runner.
      if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
        followedLinks += 1
        precondition(followedLinks < 40, "Test folder has a symlink loop")
        if target.hasPrefix("/") { resolved.removeAll() }
        pending.insert(contentsOf: target.split(separator: "/").map(String.init), at: 0)
      } else {
        resolved.append(component)
      }
    }
    return "/" + resolved.joined(separator: "/")
  }

  static func problem(_ name: String, path: String?, live: URL) -> String? {
    guard let path, !path.isEmpty else { return nil }
    let candidate = canonical(URL(fileURLWithPath: path, isDirectory: true))
    let root = canonical(live)
    guard candidate == root || candidate.hasPrefix(root + "/") else { return nil }
    return "\(name) points into the installed app's folder (\(root)). Refusing to run tests."
  }

  static var liveData: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Dict Local AI", isDirectory: true)
  }

  static var liveLogs: URL {
    FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Logs/Dict Local AI", isDirectory: true)
  }

  static var root: URL {
    if let path = ProcessInfo.processInfo.environment["DICT_TEST_ROOT"], !path.isEmpty {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return FileManager.default.temporaryDirectory
  }

  static func plan(
    root: URL, environment: [String: String], liveData: URL, liveLogs: URL, runID: String
  ) -> Result<(run: URL, variables: [(name: String, path: String)]), BootstrapError> {
    var problems = [
      problem("DICT_DATA_DIR", path: environment["DICT_DATA_DIR"], live: liveData),
      problem("DICT_LOG_DIR", path: environment["DICT_LOG_DIR"], live: liveLogs),
      problem("test root", path: root.path, live: liveData),
      problem("test root", path: root.path, live: liveLogs),
    ]
    let run = root.appendingPathComponent("dict-test-run-\(runID)", isDirectory: true)
    var variables: [(name: String, path: String)] = []
    for (name, folder, live) in [
      ("DICT_DATA_DIR", "data", liveData), ("DICT_LOG_DIR", "logs", liveLogs),
    ] where (environment[name] ?? "").isEmpty {
      let url = run.appendingPathComponent(folder, isDirectory: true)
      problems.append(problem("\(name) (created)", path: url.path, live: live))
      variables.append((name, url.path))
    }
    if let first = problems.compactMap({ $0 }).first { return .failure(BootstrapError(first)) }
    return .success((run, variables))
  }

  struct BootstrapError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  private static let once: Void = {
    let planned = plan(
      root: root, environment: ProcessInfo.processInfo.environment, liveData: liveData,
      liveLogs: liveLogs, runID: UUID().uuidString)
    switch planned {
    case .failure(let error):
      fatalError("\(error)")
    case .success(let plan):
      guard !plan.variables.isEmpty else { return }
      for variable in plan.variables {
        do {
          try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: variable.path), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        } catch {
          fatalError("Cannot create \(variable.path): \(error)")
        }
        let live = variable.name == "DICT_DATA_DIR" ? liveData : liveLogs
        if let message = problem(variable.name, path: variable.path, live: live) {
          fatalError(message)
        }
        if setenv(variable.name, variable.path, 1) != 0 {
          fatalError("setenv failed for \(variable.name)")
        }
      }
      cleanupPath = plan.run.path
      atexit { if let path = cleanupPath { try? FileManager.default.removeItem(atPath: path) } }
    }
  }()

  static func run() { _ = once }
}

extension ShortcutEventTapDriver {
  static let inert = ShortcutEventTapDriver(
    create: { _ in nil }, setEnabled: { _, _ in }, isEnabled: { _ in false })
}

class IsolatedTestCase: XCTestCase {
  override class func setUp() {
    super.setUp()
    TestBootstrap.run()
  }
}
