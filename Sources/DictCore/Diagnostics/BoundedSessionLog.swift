import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

public final class BoundedSessionLog {
  public static let segmentBytes = 2 * 1_024 * 1_024
  public static let retainedSegments = 7

  public let activeURL: URL
  private let maximumBytes: Int
  private let maximumArchives: Int
  private var handle: FileHandle?
  private var archives: [URL] = []
  private var sequence = 0

  public init(
    url: URL, maximumBytes: Int = BoundedSessionLog.segmentBytes,
    maximumArchives: Int = BoundedSessionLog.retainedSegments
  ) throws {
    guard maximumBytes > 0, maximumArchives > 0 else { throw CocoaError(.fileWriteUnknown) }
    activeURL = url
    self.maximumBytes = maximumBytes
    self.maximumArchives = maximumArchives
    handle = try Self.openNew(url)
  }

  private static func openNew(_ url: URL) throws -> FileHandle {
    let fd = url.path.withCString {
      open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    }
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  public func append(_ data: Data) throws {
    guard !data.isEmpty else { return }
    guard data.count <= maximumBytes, let handle else { throw CocoaError(.fileWriteUnknown) }
    let offset = try handle.offset()
    if offset > UInt64(maximumBytes - data.count) { try rotate() }
    guard let current = self.handle else { throw CocoaError(.fileWriteUnknown) }
    try current.write(contentsOf: data)
  }

  private func rotate() throws {
    guard let previous = handle, sequence < 999_999 else { throw CocoaError(.fileWriteUnknown) }
    let fm = FileManager.default
    if archives.count == maximumArchives {
      try fm.removeItem(at: archives[0])
      archives.removeFirst()
    }
    let number = sequence + 1
    let name =
      activeURL.deletingPathExtension().lastPathComponent
      + String(format: "-r%06d.log", number)
    let archive = activeURL.deletingLastPathComponent().appendingPathComponent(name)
    try fm.moveItem(at: activeURL, to: archive)
    do {
      let replacement = try Self.openNew(activeURL)
      handle = replacement
      try? previous.close()
      archives.append(archive)
      sequence = number
    } catch {
      if (try? fm.moveItem(at: archive, to: activeURL)) == nil {
        try? previous.close()
        handle = nil
      }
      throw error
    }
  }
}
