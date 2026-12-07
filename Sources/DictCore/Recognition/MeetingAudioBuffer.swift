import Foundation

public enum MeetingBufferError: Error, Sendable { case invalidTime, backlogExceeded }

public struct MeetingAudioBuffer: Sendable {
  public static let capacity = 120 * AudioWindow.sampleRate
  private enum Piece: Sendable {
    case audio([Float])
    case silence(Int)
    var count: Int {
      switch self {
      case .audio(let samples): return samples.count
      case .silence(let count): return count
      }
    }
  }
  private var pieces: [Piece] = []
  private var length = 0
  private var held = 0
  private var base = 0
  private var cursor = 0
  private var timeline = MeetingTimeline()
  public var count: Int { length }
  public private(set) var rewinds = 0
  public init() {}

  @discardableResult
  public mutating func append(_ input: [Float], at seconds: Double) throws
    -> MeetingTimeline.Placement
  {
    guard seconds.isFinite, seconds >= 0 else {
      throw MeetingBufferError.invalidTime
    }
    guard !input.isEmpty else { return .init(pad: 0, drop: 0, keep: 0) }
    var next = timeline
    let place = next.place(count: input.count, at: seconds)
    guard held + place.keep <= Self.capacity else {
      throw MeetingBufferError.backlogExceeded
    }
    timeline = next
    if place.rewound > 0 { rewinds += 1 }
    if place.pad > 0 { add(.silence(place.pad)) }
    if place.keep > 0 { add(.audio(Array(input.dropFirst(place.drop).prefix(place.keep)))) }
    return place
  }

  private mutating func add(_ piece: Piece) {
    length += piece.count
    switch piece {
    case .silence(let count):
      if case .silence(let before)? = pieces.last {
        pieces[pieces.count - 1] = .silence(before + count)
      } else {
        pieces.append(piece)
      }
    case .audio(let samples):
      held += samples.count
      if case .audio(var before)? = pieces.last {
        pieces[pieces.count - 1] = .silence(0)
        before.append(contentsOf: samples)
        pieces[pieces.count - 1] = .audio(before)
      } else {
        pieces.append(piece)
      }
    }
  }

  private func slice(_ range: Range<Int>) -> [Float] {
    var result: [Float] = []
    result.reserveCapacity(range.count)
    var position = 0
    for piece in pieces {
      let end = position + piece.count
      defer { position = end }
      if end <= range.lowerBound { continue }
      if position >= range.upperBound { break }
      let from = max(range.lowerBound, position) - position
      let to = min(range.upperBound, end) - position
      switch piece {
      case .audio(let samples): result.append(contentsOf: samples[from..<to])
      case .silence: result.append(contentsOf: repeatElement(Float(0), count: to - from))
      }
    }
    return result
  }

  private mutating func discard(_ count: Int) {
    var left = count
    while left > 0, let first = pieces.first {
      if first.count <= left {
        left -= first.count
        if case .audio(let samples) = first { held -= samples.count }
        pieces.removeFirst()
      } else {
        switch first {
        case .audio(let samples):
          pieces[0] = .audio(Array(samples.dropFirst(left)))
          held -= left
        case .silence(let size): pieces[0] = .silence(size - left)
        }
        left = 0
      }
    }
    length -= count
  }

  public var hasReadyWindow: Bool {
    AudioWindow.next(start: cursor, available: length, final: false) != nil
  }

  public func peekTail(maximumSamples: Int = AudioWindow.chunkSamples) -> (
    samples: [Float], window: AudioWindow, offset: Double
  )? {
    let start = max(cursor, length - maximumSamples)
    guard let window = AudioWindow.next(start: start, available: length, final: true) else {
      return nil
    }
    return (slice(window.read), window, Double(base) / Double(AudioWindow.sampleRate))
  }

  public mutating func take(final: Bool) -> (samples: [Float], window: AudioWindow, offset: Double)?
  {
    guard let window = AudioWindow.next(start: cursor, available: length, final: final)
    else { return nil }
    let output = slice(window.read)
    let offset = Double(base) / Double(AudioWindow.sampleRate)
    cursor = window.keep.upperBound
    let drop = max(0, cursor - AudioWindow.contextSamples)
    if drop > 0 {
      discard(drop)
      base += drop
      cursor -= drop
    }
    return (output, window, offset)
  }
}
