import Foundation

public enum VoiceSampleAudio {
  public static let sampleRate = 16_000
  public static let minimumWindowSpeechShare = 0.7
  public static let clipLevel = 0.99
  public static let quietDBFS = -45.0
  static let frameSamples = 160
  static let quietFrameSamples = 320

  public static func samples(seconds: Double) -> Int {
    Int((seconds * Double(sampleRate)).rounded(.toNearestOrEven))
  }

  public static func windowStarts(
    sampleCount: Int, segments: [VoiceEnrollmentGate.SpeechSegment], windowSamples: Int
  ) -> [Int] {
    let step = Int((Double(windowSamples) / 2).rounded(.toNearestOrEven))
    guard windowSamples > 0, step > 0, sampleCount >= windowSamples else { return [] }
    var spans: [(start: Int, end: Int)] = []
    for segment in segments.sorted(by: { $0.start < $1.start }) {
      let first = min(max(0, samples(seconds: segment.start)), sampleCount)
      let last = min(max(0, samples(seconds: segment.end)), sampleCount)
      guard first < last else { continue }
      if let tail = spans.last, first <= tail.end {
        spans[spans.count - 1].end = max(tail.end, last)
      } else {
        spans.append((first, last))
      }
    }
    var before = [Int](repeating: 0, count: spans.count)
    for index in spans.indices.dropFirst() {
      before[index] = before[index - 1] + spans[index - 1].end - spans[index - 1].start
    }
    func speech(before position: Int) -> Int {
      var low = 0
      var high = spans.count
      while low < high {
        let middle = (low + high) / 2
        if spans[middle].start < position { low = middle + 1 } else { high = middle }
      }
      guard low > 0 else { return 0 }
      let span = spans[low - 1]
      return before[low - 1] + min(position, span.end) - span.start
    }
    return stride(from: 0, through: sampleCount - windowSamples, by: step).filter {
      Double(speech(before: $0 + windowSamples) - speech(before: $0)) / Double(windowSamples)
        >= minimumWindowSpeechShare
    }
  }

  public static func signalStats(
    samples pcm: [Int16], segments: [VoiceEnrollmentGate.SpeechSegment]
  ) -> VoiceEnrollmentGate.SignalStats {
    var total = 0
    var quiet = 0
    for segment in segments {
      let first = min(max(0, samples(seconds: segment.start)), pcm.count)
      let last = min(max(0, samples(seconds: segment.end)), pcm.count)
      guard first < last else { continue }
      let frames = quietFrames(in: pcm[first..<last])
      total += frames.total
      quiet += frames.quiet
    }
    return signalStats(
      clipped: clippedCount(in: pcm[...]), samples: pcm.count, quietFrames: (total, quiet))
  }

  public static func signalStats(
    clipped: Int, samples count: Int, quietFrames frames: (total: Int, quiet: Int)
  ) -> VoiceEnrollmentGate.SignalStats {
    .init(
      clippedShare: count == 0 ? 0 : Double(clipped) / Double(count),
      quietShare: frames.total == 0 ? 0 : Double(frames.quiet) / Double(frames.total))
  }

  public static func clippedCount(in pcm: ArraySlice<Int16>) -> Int {
    let limit = Int(clipLevel * 32_768)
    return pcm.reduce(0) { $0 + (abs(Int($1)) >= limit ? 1 : 0) }
  }

  public static func quietFrames(in pcm: ArraySlice<Int16>) -> (total: Int, quiet: Int) {
    let floor = pow(10, quietDBFS / 20)
    let frames = pcm.count / quietFrameSamples
    var quiet = 0
    for frame in 0..<frames {
      let from = pcm.startIndex + frame * quietFrameSamples
      var energy = 0.0
      for value in pcm[from..<from + quietFrameSamples] {
        let x = Double(value) / 32_768
        energy += x * x
      }
      if (energy / Double(quietFrameSamples)).squareRoot() < floor { quiet += 1 }
    }
    return (frames, quiet)
  }

  struct SpeechGeometry {
    private let prefix: [Int]
    private let size: Int

    init(segments: [VoiceEnrollmentGate.SpeechSegment], windowSamples: Int) {
      size = windowSamples / frameSamples
      var last = 0
      var ranges: [(Int, Int)] = []
      for segment in segments {
        let first = samples(seconds: segment.start) / frameSamples
        let end = samples(seconds: segment.end) / frameSamples
        ranges.append((first, end))
        last = max(last, end)
      }
      var diff = [Int](repeating: 0, count: last + 2)
      for (first, end) in ranges where first < end {
        diff[first] += 1
        diff[end] -= 1
      }
      var flag = 0
      var running = 0
      var sums = [Int](repeating: 0, count: last + 1)
      for i in 0..<last {
        flag += diff[i]
        running += flag > 0 ? 1 : 0
        sums[i + 1] = running
      }
      prefix = sums
    }

    func speechFrames(inWindowsAt starts: [Int]) -> Int {
      var total = 0
      var edge = -1
      for start in starts.map({ $0 / VoiceSampleAudio.frameSamples }).sorted() {
        let begin = min(max(start, edge), prefix.count - 1)
        let end = min(start + size, prefix.count - 1)
        if end > begin {
          total += prefix[end] - prefix[begin]
          edge = end
        }
      }
      return total
    }
  }
}
