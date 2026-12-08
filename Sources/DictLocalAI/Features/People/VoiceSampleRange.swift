import DictCore
import Foundation

struct VoiceSampleRange: Equatable, Sendable {
  enum Failure: Error { case invalidBounds, outsideFile }
  let samples: Range<Int>

  init(start: Double, end: Double) throws {
    let rate = Double(VoiceSampleAudio.sampleRate)
    guard start.isFinite, end.isFinite, start >= 0, end > start,
      end - start <= 60, end < Double(Int.max / VoiceSampleAudio.sampleRate)
    else { throw Failure.invalidBounds }
    let lower = Int((start * rate).rounded(.up))
    let upper = Int((end * rate).rounded(.down))
    guard lower < upper else { throw Failure.invalidBounds }
    samples = lower..<upper
  }

  func select(from source: VoiceSampleSource) throws -> VoiceSampleSource {
    let next = try source.open()
    var position = 0
    var selected: [Float] = []
    selected.reserveCapacity(samples.count)
    while position < samples.upperBound {
      let block = try next()
      guard !block.isEmpty else { throw Failure.outsideFile }
      let first = max(samples.lowerBound - position, 0)
      let last = min(samples.upperBound - position, block.count)
      if first < last { selected.append(contentsOf: block[first..<last]) }
      position += min(block.count, samples.upperBound - position)
    }
    guard selected.count == samples.count else { throw Failure.outsideFile }
    return VoiceSampleSource(samples: selected)
  }
}
