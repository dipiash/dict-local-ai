import Foundation
import XCTest

final class TinyVolume {
  let mount: URL
  private let image: URL
  private var device: String
  private var attached = true
  private var volumeID: dev_t
  private let capacity: Int

  private init(mount: URL, image: URL, device: String, capacity: Int) throws {
    self.mount = mount
    self.image = image
    self.device = device
    self.capacity = capacity
    volumeID = try Self.deviceID(of: mount)
  }

  private static func deviceID(of url: URL) throws -> dev_t {
    var info = stat()
    guard stat(url.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    return info.st_dev
  }

  static func with(megabytes: Int = 3, _ body: (TinyVolume) throws -> Void) throws {
    let root = TestBootstrap.root
      .appendingPathComponent("dict-fault-\(UUID().uuidString)", isDirectory: true)
    let mount = root.appendingPathComponent("mount", isDirectory: true)
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
    let image = root.appendingPathComponent("volume.dmg")
    let device: String
    do {
      try run(
        "/usr/bin/hdiutil",
        ["create", "-size", "\(megabytes)m", "-fs", "HFS+", "-volname", "dictfault", image.path])
      device = try attach(image: image, mount: mount, readOnly: false)
    } catch {
      try? FileManager.default.removeItem(at: root)
      throw error
    }
    let volume = try TinyVolume(
      mount: mount, image: image, device: device, capacity: megabytes * 1_048_576)

    var failure: Error?
    do { try body(volume) } catch { failure = error }
    do {
      try volume.detach()
      try? FileManager.default.removeItem(at: root)
    } catch {
      failure = failure ?? error
    }
    if let failure { throw failure }
  }

  private static func attach(image: URL, mount: URL, readOnly: Bool) throws -> String {
    var arguments = ["attach", "-plist", "-mountpoint", mount.path, "-nobrowse", "-noverify"]
    if readOnly { arguments.append("-readonly") }
    let output = try run("/usr/bin/hdiutil", arguments + [image.path])
    let plist = try PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil)
    let entities = (plist as? [String: Any])?["system-entities"] as? [[String: Any]] ?? []
    let names = entities.compactMap { $0["dev-entry"] as? String }
    guard let device = names.min(by: { $0.count < $1.count }) else {
      throw NSError(
        domain: "TinyVolume", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "hdiutil attach returned no device"])
    }
    return device
  }

  func detach() throws {
    guard attached else { return }
    var lastError: Error?
    for attempt in 0..<5 {
      do {
        try Self.run("/usr/bin/hdiutil", ["detach", device] + (attempt >= 1 ? ["-force"] : []))
        attached = false
        return
      } catch {
        lastError = error
        Thread.sleep(forTimeInterval: 0.5)
      }
    }
    throw lastError ?? NSError(domain: "TinyVolume", code: 2)
  }

  func remount(readOnly: Bool) throws {
    try detach()
    device = try Self.attach(image: image, mount: mount, readOnly: readOnly)
    attached = true
    volumeID = try Self.deviceID(of: mount)
  }

  struct FillError: Error, CustomStringConvertible {
    let description: String
  }

  func fill(leaving: Int = 0) throws {
    let url = mount.appendingPathComponent("filler.bin")
    guard try Self.deviceID(of: mount) == volumeID else {
      throw FillError(description: "The mount point is not the image volume any more")
    }
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_dev == volumeID else {
      unlink(url.path)
      throw FillError(description: "The filler file is not on the image volume")
    }
    var written = 0
    let limit = capacity + 1_048_576
    for size in [64 * 1024, 4 * 1024, 512, 1] {
      let block = Data(count: size)
      while true {
        guard written < limit else {
          throw FillError(description: "Wrote more than the image size and found no end")
        }
        do { try handle.write(contentsOf: block) } catch { break }
        written += size
      }
    }
    if leaving > 0 { try handle.truncate(atOffset: try handle.offset() - UInt64(leaving)) }
  }

  func freeFiller() throws {
    try FileManager.default.removeItem(at: mount.appendingPathComponent("filler.bin"))
  }

  var freeBytes: Int? {
    try? mount.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
  }

  @discardableResult
  static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 60) throws
    -> String
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let outputFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-tool-\(UUID().uuidString).txt")
    FileManager.default.createFile(atPath: outputFile.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: outputFile) }
    let sink = try FileHandle(forWritingTo: outputFile)
    defer { try? sink.close() }
    process.standardOutput = sink
    process.standardError = sink
    try process.run()
    guard ChildTest.wait(process, timeout: timeout) else {
      throw NSError(
        domain: "TinyVolume", code: 3,
        userInfo: [
          NSLocalizedDescriptionKey:
            "\(tool) \(arguments.first ?? "") did not finish in \(timeout) s"
        ])
    }
    let text = (try? String(contentsOf: outputFile, encoding: .utf8)) ?? ""
    guard process.terminationStatus == 0 else {
      throw NSError(
        domain: "TinyVolume", code: Int(process.terminationStatus),
        userInfo: [NSLocalizedDescriptionKey: "\(tool) \(arguments.first ?? ""): \(text)"])
    }
    return text
  }
}

enum SQLiteShell {
  static func query(_ database: URL, _ sql: String) throws -> String {
    try TinyVolume.run("/usr/bin/sqlite3", [database.path, sql])
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

enum ChildTest {
  static func process(filter: String) throws -> Process {
    let developer = try TinyVolume.run("/usr/bin/xcode-select", ["-p"], timeout: 30)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let process = Process()
    process.executableURL = URL(
      fileURLWithPath: developer
        + "/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
    )
    process.arguments = ["-XCTest", filter, Bundle(for: TestIsolationTests.self).bundlePath]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    return process
  }

  static func wait(_ process: Process, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    guard process.isRunning else { return true }
    process.terminate()
    Thread.sleep(forTimeInterval: 0.5)
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    process.waitUntilExit()
    return false
  }
}

final class SQLiteLockHolder {
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()

  init(database: URL) throws {
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [database.path]
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    input.fileHandleForWriting.write(Data("BEGIN IMMEDIATE;\nSELECT 'lock-held';\n".utf8))
    let marker = DispatchSemaphore(value: 0)
    output.fileHandleForReading.readabilityHandler = { handle in
      if String(decoding: handle.availableData, as: UTF8.self).contains("lock-held") {
        marker.signal()
      }
    }
    guard marker.wait(timeout: .now() + 10) == .success else {
      release()
      throw NSError(
        domain: "SQLiteLockHolder", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The lock was not confirmed in 10 s"])
    }
  }

  func release() {
    output.fileHandleForReading.readabilityHandler = nil
    if process.isRunning {
      input.fileHandleForWriting.write(Data("ROLLBACK;\n.quit\n".utf8))
      _ = ChildTest.wait(process, timeout: 5)
    }
    try? input.fileHandleForWriting.close()
  }

  deinit { release() }
}
