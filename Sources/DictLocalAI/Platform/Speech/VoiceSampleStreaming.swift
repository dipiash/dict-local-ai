import DictCore
import Foundation

struct VoiceSampleSource: Sendable {
  static let blockSamples = VoiceSampleAudio.sampleRate

  let open: @Sendable () throws -> () throws -> [Float]

  init(open: @escaping @Sendable () throws -> () throws -> [Float]) { self.open = open }

  init(samples: [Float]) {
    open = {
      var position = 0
      return {
        let end = min(position + Self.blockSamples, samples.count)
        defer { position = end }
        return Array(samples[position..<end])
      }
    }
  }
}

extension VoiceSampleSource {
  func allSamples() throws -> [Float] {
    let next = try open()
    var all: [Float] = []
    while case let block = try next(), !block.isEmpty { all += block }
    return all
  }
}

extension VoiceSampleAnalyzer {
  func analyze(source: VoiceSampleSource) throws -> VoiceSampleAnalysis {
    let rate = Double(VoiceSampleAudio.sampleRate)
    let (speech, trimmed, total) = try scanSpeech(in: source)
    let sampleCount = trimmed ? (speech.last?.upperBound ?? total) : total
    let segments = speech.map {
      VoiceEnrollmentGate.SpeechSegment(
        start: Double($0.lowerBound) / rate, end: Double($0.upperBound) / rate)
    }
    let starts = gate.windowStarts(sampleCount: sampleCount, segments: segments)
    let kept = try keepSpeechAudio(
      source, sampleCount: sampleCount, segments: speech, windowStarts: starts)
    var cutStarts: [Int] = []
    let verdict = try gate.evaluate(
      modelID: VoiceProfileModel.id, segments: segments, signal: kept.signal
    ) {
      let length = gate.windowSamples
      cutStarts = starts
      return (
        starts,
        try starts.map { start in
          let window = SpeakerTurnRefiner.Window(
            slot: "sample@\(start)", start: 0, end: Double(length) / rate)
          return try embedder.embeddings(
            samples: kept.audio.slice(start..<(start + length)), windows: [window])[0]
        }
      )
    }
    return VoiceSampleAnalysis(
      verdict: verdict, speechTrimmed: trimmed, segments: segments, windowStarts: cutStarts)
  }

  private func scanSpeech(in source: VoiceSampleSource) throws -> (
    speech: [Range<Int>], trimmed: Bool, total: Int
  ) {
    let limit = Self.maximumSpeechSeconds * VoiceSampleAudio.sampleRate
    var stream = SileroSpeechStream(model: frameModel)
    var tracker = SpeechSegmentTracker(settings: .voiceSample)
    var total = 0
    var counted = 0
    var closedSpeech = 0
    let silenceSamples =
      SpeechSegmenterSettings.voiceSample.minSilenceMs * VoiceSampleAudio.sampleRate / 1000
    var enough = false
    let next = try source.open()
    while !enough {
      let block = try next()
      if block.isEmpty { break }
      total += block.count
      for probability in try stream.append(block) { tracker.add(probability) }
      while counted < tracker.closed.count {
        let raw = tracker.closed[counted]
        if raw.kept { closedSpeech += raw.end - raw.start }
        counted += 1
      }
      let openSpeech = tracker.openStart.map {
        max(0, tracker.frames * SileroSpeechStream.frameSamples - silenceSamples - $0)
      }
      enough = closedSpeech + (openSpeech ?? 0) > limit
    }
    if !enough { for probability in try stream.finish() { tracker.add(probability) } }
    let cut = Self.firstSpeech(
      tracker.segments(sampleCount: total), seconds: Self.maximumSpeechSeconds)
    return (cut.segments, cut.trimmed, total)
  }

  private func keepSpeechAudio(
    _ source: VoiceSampleSource, sampleCount: Int, segments: [Range<Int>], windowStarts: [Int]
  ) throws -> (audio: KeptAudio, signal: VoiceEnrollmentGate.SignalStats) {
    var wanted = segments + windowStarts.map { $0..<($0 + gate.windowSamples) }
    wanted.sort { $0.lowerBound < $1.lowerBound }
    var merged: [Range<Int>] = []
    for range in wanted {
      if let last = merged.last, range.lowerBound <= last.upperBound {
        merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
      } else {
        merged.append(range)
      }
    }
    var audio = KeptAudio(ranges: merged)
    var position = 0
    var clipped = 0
    let next = try source.open()
    while position < sampleCount {
      var block = try next()
      if block.isEmpty { break }
      if position + block.count > sampleCount {
        block.removeLast(position + block.count - sampleCount)
      }
      let pcm = block.map { Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded()))) }
      clipped += VoiceSampleAudio.clippedCount(in: pcm[...])
      audio.add(block, at: position)
      position += block.count
    }
    var frames = (total: 0, quiet: 0)
    for segment in segments {
      let pcm = audio.slice(segment).map {
        Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded())))
      }
      let counted = VoiceSampleAudio.quietFrames(in: pcm[...])
      frames = (frames.total + counted.total, frames.quiet + counted.quiet)
    }
    return (
      audio,
      VoiceSampleAudio.signalStats(clipped: clipped, samples: position, quietFrames: frames)
    )
  }
}

private struct KeptAudio {
  private let ranges: [Range<Int>]
  private var pieces: [[Float]]

  init(ranges: [Range<Int>]) {
    self.ranges = ranges
    pieces = ranges.map { [Float](repeating: 0, count: $0.count) }
  }

  mutating func add(_ block: [Float], at position: Int) {
    let blockRange = position..<(position + block.count)
    for (index, range) in ranges.enumerated() {
      if range.lowerBound >= blockRange.upperBound { break }
      let common = range.clamped(to: blockRange)
      guard !common.isEmpty else { continue }
      pieces[index].replaceSubrange(
        (common.lowerBound - range.lowerBound)..<(common.upperBound - range.lowerBound),
        with: block[(common.lowerBound - position)..<(common.upperBound - position)])
    }
  }

  func slice(_ wanted: Range<Int>) -> [Float] {
    guard
      let index = ranges.firstIndex(where: {
        $0.lowerBound <= wanted.lowerBound && wanted.upperBound <= $0.upperBound
      })
    else { return [] }
    let base = ranges[index].lowerBound
    return Array(pieces[index][(wanted.lowerBound - base)..<(wanted.upperBound - base)])
  }
}
