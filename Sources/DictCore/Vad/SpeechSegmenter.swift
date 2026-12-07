import Foundation

public struct SpeechSegmenterSettings: Equatable, Sendable {
  public var threshold: Double
  public var exitThreshold: Double
  public var minSpeechMs: Int
  public var minSilenceMs: Int
  public var padMs: Int

  public init(
    threshold: Double, exitThreshold: Double, minSpeechMs: Int, minSilenceMs: Int, padMs: Int
  ) {
    self.threshold = threshold
    self.exitThreshold = exitThreshold
    self.minSpeechMs = minSpeechMs
    self.minSilenceMs = minSilenceMs
    self.padMs = padMs
  }
}

public struct SpeechSegmentTracker: Sendable {
  public struct Raw: Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let kept: Bool
  }

  private static let rate = Double(SileroSpeechStream.sampleRate)
  private let settings: SpeechSegmenterSettings
  private let minSpeech: Double
  private let minSilence: Double
  public let pad: Double
  public private(set) var closed: [Raw] = []
  public private(set) var openStart: Int?
  private var silenceStart = 0
  public private(set) var frames = 0

  public init(settings: SpeechSegmenterSettings) {
    self.settings = settings
    minSpeech = Self.rate * Double(settings.minSpeechMs) / 1000
    minSilence = Self.rate * Double(settings.minSilenceMs) / 1000
    pad = Self.rate * Double(settings.padMs) / 1000
  }

  public mutating func add(_ value: Float) {
    let probability = Double(value)
    let current = SileroSpeechStream.frameSamples * frames
    frames += 1
    if probability >= settings.threshold && silenceStart != 0 { silenceStart = 0 }
    if probability >= settings.threshold && openStart == nil {
      openStart = current
      return
    }
    if probability < settings.exitThreshold, let start = openStart {
      if silenceStart == 0 { silenceStart = current }
      if Double(current - silenceStart) < minSilence { return }
      closed.append(
        Raw(start: start, end: silenceStart, kept: Double(silenceStart - start) > minSpeech))
      openStart = nil
      silenceStart = 0
    }
  }

  public func segments(sampleCount: Int) -> [Range<Int>] {
    var found = closed.filter(\.kept).map { (start: $0.start, end: $0.end) }
    if let start = openStart, Double(sampleCount - start) > minSpeech {
      found.append((start, sampleCount))
    }
    for index in found.indices {
      if index == 0 { found[index].start = Int(max(0, Double(found[index].start) - pad)) }
      if index != found.count - 1 {
        let gap = Double(found[index + 1].start - found[index].end)
        if gap < 2 * pad {
          let half = Int(gap / 2)
          found[index].end += half
          found[index + 1].start = max(0, found[index + 1].start - half)
        } else {
          found[index].end = Int(min(Double(sampleCount), Double(found[index].end) + pad))
          found[index + 1].start = Int(max(0, Double(found[index + 1].start) - pad))
        }
      } else {
        found[index].end = Int(min(Double(sampleCount), Double(found[index].end) + pad))
      }
    }
    return found.map { $0.start..<$0.end }
  }
}

public enum SpeechSegmenter {
  public static func segments(
    probabilities: [Float], sampleCount: Int, settings: SpeechSegmenterSettings
  ) -> [Range<Int>] {
    var tracker = SpeechSegmentTracker(settings: settings)
    for value in probabilities { tracker.add(value) }
    return tracker.segments(sampleCount: sampleCount)
  }
}
