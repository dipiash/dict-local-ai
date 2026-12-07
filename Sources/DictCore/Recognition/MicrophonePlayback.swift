import Foundation

public enum MicrophonePlayback {
  public static let margin = 0.3
  public static let fade = 0.03

  public static func intervals(
    segments: [TranscriptSegment], duration: Double
  ) -> [ClosedRange<Double>] {
    guard duration.isFinite, duration > 0 else { return [] }
    let padded = segments.filter(isMicrophone).compactMap { segment -> ClosedRange<Double>? in
      guard segment.start.isFinite, segment.end.isFinite, segment.end > segment.start else {
        return nil
      }
      let start = max(0, segment.start - margin)
      let end = min(duration, segment.end + margin)
      return start < end ? start...end : nil
    }.sorted { $0.lowerBound < $1.lowerBound }
    var merged: [ClosedRange<Double>] = []
    for interval in padded {
      if let last = merged.last, interval.lowerBound - last.upperBound < margin {
        merged[merged.count - 1] = last.lowerBound...max(last.upperBound, interval.upperBound)
      } else {
        merged.append(interval)
      }
    }
    return merged
  }

  public static func clamped(
    _ intervals: [ClosedRange<Double>], to duration: Double
  ) -> [ClosedRange<Double>] {
    guard duration.isFinite, duration > 0 else { return [] }
    return intervals.compactMap { interval in
      let end = min(duration, interval.upperBound)
      return interval.lowerBound < end ? interval.lowerBound...end : nil
    }
  }

  private static func isMicrophone(_ segment: TranscriptSegment) -> Bool {
    guard let channel = segment.channel else {
      return MicrophoneSpeakers.isMicrophoneSlot(segment.speakerID)
    }
    return channel == OwnVoice.channel
  }
}
