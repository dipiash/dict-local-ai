import Foundation

public enum OwnVoice {
  public static let speakerID = "me"
  public static let provisionalID = "mic"
  public static let channel = "microphone"
  public static let systemChannel = "system"
  static let pause = 0.8
  static let tail = 0.25

  public static func utterances(tokens: [RecognizedToken], windowEnd: Double) -> [TranscriptSegment]
  {
    var groups: [[RecognizedToken]] = []
    for token in tokens.sorted(by: { $0.time < $1.time }) {
      if let last = groups.last?.last, token.time - last.time <= pause {
        groups[groups.count - 1].append(token)
      } else {
        groups.append([token])
      }
    }
    return groups.compactMap { group in
      let text = TranscriptCleanup.apply(group.map(\.piece).joined())
      guard !text.isEmpty, let first = group.first, let last = group.last else { return nil }
      let end = max(first.time, min(windowEnd, last.time + tail))
      return TranscriptSegment(
        start: first.time, end: end, text: text, speakerID: provisionalID, channel: channel,
        words: timedWords(group, end: end))
    }
  }

  private static func timedWords(_ group: [RecognizedToken], end: Double) -> [TimedWord] {
    var pieces: [(text: String, start: Double)] = []
    for token in group {
      if pieces.isEmpty || token.piece.first?.isWhitespace == true {
        pieces.append((token.piece, token.time))
      } else {
        pieces[pieces.count - 1].text += token.piece
      }
    }
    return pieces.enumerated().map { index, piece in
      let next = index + 1 < pieces.count ? pieces[index + 1].start : end
      return TimedWord(text: piece.text, start: piece.start, end: max(piece.start, next))
    }
  }
}

public enum EchoFilter {
  public static let window = 1.5
  public static let singleWordWindow = 0.3
  static let minimumRun = 2

  static let maximumRest = 2

  public struct Reference: Sendable {
    private var segments: [TranscriptSegment] = []
    private var maximumEnd: [Double] = []

    public init(_ segments: [TranscriptSegment] = []) { add(segments) }

    public mutating func add(_ new: [TranscriptSegment]) {
      guard !new.isEmpty else { return }
      var inOrder = true
      var last = segments.last?.start ?? -Double.infinity
      for segment in new {
        if segment.start < last { inOrder = false }
        last = segment.start
      }
      if inOrder {
        for segment in new {
          segments.append(segment)
          maximumEnd.append(max(maximumEnd.last ?? -Double.infinity, segment.end))
        }
        return
      }
      segments = (segments + new).enumerated()
        .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
      var running = -Double.infinity
      maximumEnd = segments.map {
        running = max(running, $0.end)
        return running
      }
    }

    func nearby(_ own: TranscriptSegment) -> [TranscriptSegment] {
      let from = own.start - EchoFilter.window
      let to = own.end + EchoFilter.window
      var low = 0
      var high = segments.count
      while low < high {
        let middle = (low + high) / 2
        if maximumEnd[middle] > from { high = middle } else { low = middle + 1 }
      }
      var result: [TranscriptSegment] = []
      var index = low
      while index < segments.count, segments[index].start < to {
        if segments[index].end > from { result.append(segments[index]) }
        index += 1
      }
      return result
    }
  }

  public static func remaining(of own: TranscriptSegment, system: [TranscriptSegment])
    -> [TranscriptSegment]
  {
    remaining(of: own, in: Reference(system))
  }

  public static func remaining(of own: TranscriptSegment, in system: Reference)
    -> [TranscriptSegment]
  {
    let ownWords = own.words.isEmpty ? spread(own) : own.words
    guard !ownWords.isEmpty else { return [] }
    let reference = system.nearby(own).flatMap(spread)
    let echo = echoMask(ownWords, reference)
    guard echo.contains(true) else { return [plain(own)] }
    var parts: [TranscriptSegment] = []
    var run: [TimedWord] = []
    func close() {
      defer { run = [] }
      guard let first = run.first, let last = run.last else { return }
      let text = TranscriptCleanup.apply(run.map(\.text).joined())
      guard !text.isEmpty else { return }
      parts.append(
        TranscriptSegment(
          start: first.start, end: last.end, text: text, speakerID: own.speakerID,
          channel: own.channel))
    }
    for (index, word) in ownWords.enumerated() {
      if echo[index] { close() } else { run.append(word) }
    }
    close()
    return parts
  }

  private static func plain(_ segment: TranscriptSegment) -> TranscriptSegment {
    TranscriptSegment(
      start: segment.start, end: segment.end, text: segment.text, speakerID: segment.speakerID,
      channel: segment.channel)
  }

  private static func echoMask(_ own: [TimedWord], _ system: [TimedWord]) -> [Bool] {
    let left = own.map { normalized($0.text) }
    let right = system.map { normalized($0.text) }
    func gap(_ i: Int, _ j: Int) -> Double {
      max(0, max(own[i].start, system[j].start) - min(own[i].end, system[j].end))
    }
    func close(_ i: Int, _ j: Int) -> Bool {
      !left[i].isEmpty && left[i] == right[j] && gap(i, j) <= window
    }
    var table = [[Int]](
      repeating: [Int](repeating: 0, count: right.count + 1), count: left.count + 1)
    for i in stride(from: left.count - 1, through: 0, by: -1) {
      for j in stride(from: right.count - 1, through: 0, by: -1) {
        table[i][j] =
          close(i, j) ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
      }
    }
    var matched = [Bool](repeating: false, count: left.count)
    var i = 0
    var j = 0
    while i < left.count, j < right.count {
      if close(i, j), table[i][j] == table[i + 1][j + 1] + 1 {
        matched[i] = true
        i += 1
        j += 1
      } else if table[i + 1][j] >= table[i][j + 1] {
        i += 1
      } else {
        j += 1
      }
    }
    var echo = [Bool](repeating: false, count: left.count)
    var start = 0
    while start < left.count {
      guard matched[start] else {
        start += 1
        continue
      }
      var end = start
      while end + 1 < left.count, matched[end + 1] { end += 1 }
      let length = end - start + 1
      for index in start...end {
        let alone = right.indices.contains {
          right[$0] == left[index] && gap(index, $0) <= singleWordWindow
        }
        if length >= minimumRun || alone { echo[index] = true }
      }
      start = end + 1
    }
    var rest = 0
    while rest < left.count {
      guard !echo[rest] else {
        rest += 1
        continue
      }
      var last = rest
      while last + 1 < left.count, !echo[last + 1] { last += 1 }
      let touches = (rest > 0 && echo[rest - 1]) || (last + 1 < left.count && echo[last + 1])
      if touches && last - rest + 1 <= maximumRest {
        for index in rest...last { echo[index] = true }
      }
      rest = last + 1
    }
    return echo
  }

  private static func spread(_ segment: TranscriptSegment) -> [TimedWord] {
    let parts = segment.text.split(whereSeparator: \.isWhitespace)
    guard !parts.isEmpty else { return [] }
    let step = (segment.end - segment.start) / Double(parts.count)
    return parts.enumerated().map { index, word in
      TimedWord(
        text: " " + word, start: segment.start + Double(index) * step,
        end: segment.start + Double(index + 1) * step)
    }
  }

  private static func normalized(_ text: String) -> String {
    String(text.lowercased().filter { $0.isLetter || $0.isNumber })
  }
}

public struct OwnVoiceFinalPlan: Sendable {
  public struct Result: Sendable {
    public let segments: [TranscriptSegment]
    public let ownerSimilarity: [String: Double]
  }

  let system: [TranscriptSegment]
  let kept: [TranscriptSegment]
  let similarity: MicrophoneSpeakers.Final.Similarity?
  let hasOwnerSample: Bool

  private var eligible: Set<String> { MicrophoneSpeakers.eligibleClusters(of: kept) }

  private func merged(_ own: [TranscriptSegment], _ similarity: [String: Double]) -> Result {
    guard !own.isEmpty else { return Result(segments: system, ownerSimilarity: similarity) }
    let all = (system + own).enumerated()
      .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
      .map(\.element)
    return Result(segments: all, ownerSimilarity: similarity)
  }

  private func named(_ similarity: [String: Double]) -> Result {
    guard self.similarity != nil else { return merged(kept, similarity) }
    return merged(
      MicrophoneSpeakers.assign(
        kept, ownerSimilarity: similarity, hasOwnerSample: hasOwnerSample), similarity)
  }

  public func immediate() -> Result? {
    guard similarity != nil, hasOwnerSample, !eligible.isEmpty else { return named([:]) }
    return nil
  }

  public func resolve() async -> Result {
    if let result = immediate() { return result }
    guard let similarity else { return named([:]) }
    let wanted = eligible
    let own = kept.filter { $0.speakerID.map(wanted.contains) ?? false }
    return named(await similarity(own))
  }
}

public struct OwnVoiceMerger: Sendable {
  private var system = EchoFilter.Reference()
  private var systemSegments: [TranscriptSegment] = []
  private var systemUntil = 0.0
  private var pending: [TranscriptSegment] = []
  private var heard: [TranscriptSegment] = []
  private var similarity: MicrophoneSpeakers.Final.Similarity?
  private var hasOwnerSample = true

  public init() {}

  public mutating func addSystem(_ segments: [TranscriptSegment], until: Double)
    -> [TranscriptSegment]
  {
    system.add(segments)
    systemSegments += segments
    systemUntil = max(systemUntil, until)
    return release()
  }

  public mutating func addOwn(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
    heard += segments
    pending += segments
    return release()
  }

  public mutating func replaceOwn(_ result: MicrophoneSpeakers.Final) {
    heard = result.segments
    pending = []
    similarity = result.similarity
    hasOwnerSample = result.hasOwnerSample
  }

  public mutating func beginFinal(system final: [TranscriptSegment]) -> OwnVoiceFinalPlan {
    system = EchoFilter.Reference(final)
    systemSegments = final
    pending = []
    let reference = system
    return OwnVoiceFinalPlan(
      system: final, kept: heard.flatMap { EchoFilter.remaining(of: $0, in: reference) },
      similarity: similarity, hasOwnerSample: hasOwnerSample)
  }

  public mutating func finalize(system final: [TranscriptSegment]) async -> [TranscriptSegment] {
    await beginFinal(system: final).resolve().segments
  }

  public mutating func beginPartial() -> OwnVoiceFinalPlan { beginFinal(system: systemSegments) }

  public mutating func finalizePartial() async -> [TranscriptSegment] {
    await beginPartial().resolve().segments
  }

  private mutating func release() -> [TranscriptSegment] {
    let ready = pending.filter { $0.end + EchoFilter.window <= systemUntil }
    guard !ready.isEmpty else { return [] }
    pending.removeAll { $0.end + EchoFilter.window <= systemUntil }
    let reference = system
    return ready.flatMap { EchoFilter.remaining(of: $0, in: reference) }
  }
}
