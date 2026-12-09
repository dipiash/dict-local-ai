import Foundation

public enum DiagnosticRetentionPolicy {
  public static let maxClosedBytes: Int64 = 128 * 1_024 * 1_024
  public static let maxAge: TimeInterval = 30 * 86_400

  public struct Entry: Sendable {
    public let name: String
    public let bytes: Int64
    public let modified: Date

    public init(name: String, bytes: Int64, modified: Date) {
      self.name = name
      self.bytes = bytes
      self.modified = modified
    }
  }

  public static func sessionPID(_ name: String) -> Int32? {
    guard name.hasSuffix(".log") else { return nil }
    let parts = name.dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 4 || parts.count == 5, parts[0] == "session", parts[1].count == 8,
      parts[2].count == 6, parts[1].allSatisfy(\.isNumber), parts[2].allSatisfy(\.isNumber),
      let pid = Int32(parts[3]), pid > 0
    else { return nil }
    if parts.count == 5 {
      let segment = parts[4]
      guard segment.count == 7, segment.first == "r",
        segment.dropFirst().allSatisfy(\.isNumber),
        let number = Int(segment.dropFirst()), number > 0
      else { return nil }
    }
    return pid
  }

  public static func removals(
    _ entries: [Entry], now: Date, maxBytes: Int64 = maxClosedBytes
  ) -> [String] {
    var remaining = max(0, maxBytes)
    var removed: [String] = []
    let cutoff = now.addingTimeInterval(-maxAge)
    for entry in entries.sorted(by: {
      $0.modified == $1.modified ? $0.name < $1.name : $0.modified > $1.modified
    }) {
      guard sessionPID(entry.name) != nil, entry.bytes >= 0 else { continue }
      if entry.modified < cutoff || entry.bytes > remaining {
        removed.append(entry.name)
      } else {
        remaining -= entry.bytes
      }
    }
    return removed
  }
}
