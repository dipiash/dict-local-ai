import Foundation

public struct WordBoundarySelector: Sendable {
  private var committedUntil: Double?
  private var emittedSuffix: [Character] = []
  private var tail: [RecognizedToken] = []
  private static let continuationTolerance = 0.25
  private static let sentenceEnds: Set<Character> = [".", "?", "!", "…"]
  public init() {}

  public mutating func select(
    tokens: [RecognizedToken], start: Double, end: Double, hasRightContext: Bool
  ) -> (tokens: [RecognizedToken], start: Double, end: Double) {
    let lower = max(start, committedUntil ?? start)
    let upper: Double
    if hasRightContext,
      let nextWord = tokens.first(where: {
        $0.time >= end && $0.time <= end + 1.0 && $0.piece.first?.isWhitespace == true
      })
    {
      upper = nextWord.time
    } else {
      upper = end
    }
    var selected = tokens.filter { $0.time >= lower && $0.time < upper }
    if let index = selected.firstIndex(where: { !$0.piece.isEmpty }),
      needsSpace(before: selected[index])
    {
      selected[index] = RecognizedToken(
        time: selected[index].time, piece: " " + selected[index].piece)
    }
    for token in selected { emittedSuffix = Array((emittedSuffix + token.piece).suffix(3)) }
    tail = tokens.filter { $0.time >= upper }
    committedUntil = upper
    return (selected, lower, upper)
  }

  private func needsSpace(before token: RecognizedToken) -> Bool {
    guard let previous = emittedSuffix.last, let char = token.piece.first, char.isLetter
    else { return false }
    if Self.sentenceEnds.contains(previous) {
      let word = emittedSuffix.dropLast()
      return word.count == 2 && word.allSatisfy(\.isLetter)
    }
    guard previous.isLetter else { return false }
    let continues = tail.prefix { $0.piece.first?.isWhitespace != true }.contains {
      $0.piece == token.piece && abs($0.time - token.time) <= Self.continuationTolerance
    }
    return !continues
  }
}
