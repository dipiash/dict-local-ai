import DictCore
import Foundation

enum HistoryVoiceSample {
  static let collectedSeconds = 120

  struct Audio: Equatable, Sendable {
    var system: URL?
    var microphone: URL?
    var isDictation = false
  }

  static let otherSlotMargin = 0.5

  enum Unavailable: Error { case noAudio }

  static func track(of slot: String, segments: [TranscriptSegment] = [], in audio: Audio) -> URL? {
    MicrophoneSpeakers.track(
      of: slot, in: segments, main: audio.system, microphone: audio.microphone,
      isDictation: audio.isDictation)
  }

  static func replies(of slot: String, in segments: [TranscriptSegment]) -> [(
    start: Double, end: Double
  )] {
    let own = MicrophoneSpeakers.isMicrophone(slot, in: segments)
    let mine = segments.filter { $0.speakerID == slot && $0.end > $0.start }
    let others = segments.filter { $0.end > $0.start && $0.speakerID != slot }.compactMap {
      other -> (start: Double, end: Double)? in
      let onMicrophone = other.channel == OwnVoice.channel
      if onMicrophone != own {
        return own ? (other.start - EchoFilter.window, other.end + EchoFilter.window) : nil
      }
      return (other.start - otherSlotMargin, other.end + otherSlotMargin)
    }
    return subtract(others, from: joined(mine.map { (start: $0.start, end: $0.end) }))
  }

  private static func joined(_ ranges: [(start: Double, end: Double)]) -> [(
    start: Double, end: Double
  )] {
    var result: [(start: Double, end: Double)] = []
    for range in ranges.sorted(by: { $0.start < $1.start }) {
      if let last = result.last, range.start <= last.end {
        result[result.count - 1].end = max(last.end, range.end)
      } else {
        result.append(range)
      }
    }
    return result
  }

  private static func subtract(
    _ cuts: [(start: Double, end: Double)], from ranges: [(start: Double, end: Double)]
  ) -> [(start: Double, end: Double)] {
    var left = ranges
    for cut in joined(cuts) {
      left = left.flatMap { range -> [(start: Double, end: Double)] in
        guard cut.end > range.start, cut.start < range.end else { return [range] }
        var parts: [(start: Double, end: Double)] = []
        if cut.start > range.start { parts.append((range.start, cut.start)) }
        if cut.end < range.end { parts.append((cut.end, range.end)) }
        return parts
      }
    }
    return left
  }

  static func samples(in source: VoiceSampleSource, replies: [(start: Double, end: Double)]) throws
    -> [Float]
  {
    let rate = Double(VoiceSampleAudio.sampleRate)
    let wanted = replies.map { Int(($0.start * rate).rounded())..<Int(($0.end * rate).rounded()) }
      .filter { !$0.isEmpty }
    let limit = collectedSeconds * VoiceSampleAudio.sampleRate
    var joined: [Float] = []
    var position = 0
    var index = 0
    let next = try source.open()
    while index < wanted.count, joined.count < limit {
      let block = try next()
      if block.isEmpty { break }
      let blockEnd = position + block.count
      while index < wanted.count, wanted[index].lowerBound < blockEnd {
        let from = max(wanted[index].lowerBound, position)
        let to = min(wanted[index].upperBound, blockEnd)
        if from < to { joined += block[(from - position)..<(to - position)] }
        guard wanted[index].upperBound <= blockEnd else { break }
        index += 1
      }
      position = blockEnd
    }
    return joined
  }

  static func source(
    of slot: String, segments: [TranscriptSegment], audio: Audio,
    reader: any VoiceSampleFileReading = AudioFileSampleReader()
  ) throws -> VoiceSampleSource {
    guard let url = track(of: slot, segments: segments, in: audio) else {
      throw Unavailable.noAudio
    }
    return VoiceSampleSource(
      samples: try samples(in: try reader.source(at: url), replies: replies(of: slot, in: segments))
    )
  }
}
