import Foundation

public enum SpeakerLayout {
  public static func hash(of segments: [TranscriptSegment]) -> String {
    var ranges: [String: [(Int, Int)]] = [:]
    for segment in segments {
      guard let slot = segment.speakerID else { continue }
      ranges[slot, default: []].append(
        (Int((segment.start * 1_000).rounded()), Int((segment.end * 1_000).rounded())))
    }
    let canonical = ranges.keys.sorted().map { slot in
      let spans = ranges[slot, default: []].sorted { ($0.0, $0.1) < ($1.0, $1.1) }
      return slot.count.description + ":" + slot + "="
        + spans.map { "\($0.0)-\($0.1)" }.joined(separator: ",")
    }.joined(separator: ";")
    var value: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in canonical.utf8 {
      value ^= UInt64(byte)
      value = value &* 0x0000_0100_0000_01B3
    }
    return String(format: "%016llx", value)
  }
}
