import XCTest

@testable import DictCore

final class WordBoundarySelectorTests: XCTestCase {
  func testWholeWordAssignedToEarlierWindow() {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: [
        .init(time: 7.8, piece: " transa"),
        .init(time: 8.1, piece: "ction"),
        .init(time: 8.6, piece: " begins"),
      ], start: 0, end: 8, hasRightContext: true)
    XCTAssertEqual(first.tokens.map(\.piece), [" transa", "ction"])
    XCTAssertEqual(first.end, 8.6)
    let second = selector.select(
      tokens: [
        .init(time: 8.1, piece: "ction"),
        .init(time: 8.6, piece: " begins"),
        .init(time: 9.3, piece: " now"),
      ], start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(second.tokens.map(\.piece), [" begins", " now"])
    XCTAssertEqual(second.start, 8.6)
  }
  func testNoShiftIfNoNewWordWithinOneSecond() {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: [
        .init(time: 7.9, piece: " end"),
        .init(time: 9.5, piece: " late"),
      ], start: 0, end: 8, hasRightContext: true)
    XCTAssertEqual(first.end, 8)
    XCTAssertEqual(first.tokens.map(\.piece), [" end"])
  }
  func testNoDuplicateAtExactBoundary() {
    var selector = WordBoundarySelector()
    _ = selector.select(
      tokens: [.init(time: 8, piece: " next")],
      start: 0, end: 8, hasRightContext: true)
    let second = selector.select(
      tokens: [.init(time: 8, piece: " next")],
      start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(second.tokens.count, 1)
  }
  func testLiveWindowStartInsideWordDoesNotGlueToPreviousWindow() {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: [.init(time: 1, piece: " Так.")], start: 0, end: 8, hasRightContext: false)
    let second = selector.select(
      tokens: [.init(time: 8.2, piece: "журные"), .init(time: 8.6, piece: " слова")],
      start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(second.tokens.map(\.piece), [" журные", " слова"])
    let words = OfflineTranscriptAligner().align(
      tokens: first.tokens + second.tokens, turns: [], duration: 16, useSpeakers: false)
    XCTAssertEqual(words.map(\.text).joined(separator: " "), "Так. журные слова")
  }
  func testFirstWindowAndPunctuationStartAreNotChanged() {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: [.init(time: 1, piece: "Так")], start: 0, end: 8, hasRightContext: false)
    XCTAssertEqual(first.tokens.map(\.piece), ["Так"])
    let second = selector.select(
      tokens: [.init(time: 8.2, piece: ".")], start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(second.tokens.map(\.piece), ["."])
  }
  func testContinuationSeenInRightContextKeepsWordAndSpeakerTogether() {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: [
        .init(time: 7.76, piece: " то"), .init(time: 8.16, piece: "чки"),
        .init(time: 8.16, piece: "."),
      ], start: 0, end: 8, hasRightContext: true)
    XCTAssertEqual(first.tokens.map(\.piece), [" то"])
    let second = selector.select(
      tokens: [
        .init(time: 8.18, piece: "чки"), .init(time: 8.18, piece: "."),
        .init(time: 9.2, piece: " дальше"),
      ], start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(second.tokens.map(\.piece), ["чки", ".", " дальше"])
    let turns = [
      SpeakerTurn(id: "a", start: 0, end: 8.16), SpeakerTurn(id: "b", start: 8.16, end: 12),
    ]
    let result = OfflineTranscriptAligner().detailedAlignment(
      tokens: first.tokens + second.tokens, turns: turns, duration: 12)
    XCTAssertEqual(
      result.words.map { $0.text.trimmingCharacters(in: .whitespaces) }, ["точки.", "дальше"])
    XCTAssertEqual(result.words[0].start, 7.76, accuracy: 0.001)
    XCTAssertEqual(result.words[0].assignedSpeaker, "a")
    XCTAssertEqual(result.words[0].end, 8.31, accuracy: 0.001)
  }
  func testEmptyFirstWindowAndExistingSpaceOnTheLeft() {
    var empty = WordBoundarySelector()
    _ = empty.select(tokens: [], start: 0, end: 8, hasRightContext: false)
    let started = empty.select(
      tokens: [.init(time: 8.2, piece: "Привет")], start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(started.tokens.map(\.piece), ["Привет"])
    var spaced = WordBoundarySelector()
    _ = spaced.select(
      tokens: [.init(time: 1, piece: " Привет ")], start: 0, end: 8, hasRightContext: false)
    let next = spaced.select(
      tokens: [.init(time: 8.2, piece: "мир")], start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(next.tokens.map(\.piece), ["мир"])
  }
  private func joined(_ left: [String], _ right: [String]) -> String {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: left.enumerated().map {
        .init(time: 0.1 + 0.1 * Double($0.offset), piece: $0.element)
      },
      start: 0, end: 8, hasRightContext: false)
    let second = selector.select(
      tokens: right.enumerated().map {
        .init(time: 8.1 + 0.1 * Double($0.offset), piece: $0.element)
      },
      start: 8, end: 16, hasRightContext: false)
    return (first.tokens + second.tokens).map(\.piece).joined()
  }
  func testSpaceOnlyForLetterJoinAndSentenceEnd() {
    XCTAssertEqual(joined([" кто", "-"], ["то"]), " кто-то")
    XCTAssertEqual(joined([" don", "'"], ["t"]), " don't")
    XCTAssertEqual(joined([" 1", ","], ["5"]), " 1,5")
    XCTAssertEqual(joined([" 10", ":"], ["30"]), " 10:30")
    XCTAssertEqual(joined([" 3", "."], ["5"]), " 3.5")
    XCTAssertEqual(joined([" т", "."], ["е", "."]), " т.е.")
    XCTAssertEqual(joined([" e", "."], ["g", "."]), " e.g.")
    XCTAssertEqual(joined([" U", "."], ["S", "."]), " U.S.")
    XCTAssertEqual(joined([" тема", "."], ["адно", ","]), " тема. адно,")
    XCTAssertEqual(joined([" Конец", "…"], ["Дальше"]), " Конец… Дальше")
    XCTAssertEqual(joined([" Так", "."], ["журные"]), " Так. журные")
    XCTAssertEqual(joined([" application"], ["loses"]), " application loses")
  }
  func testKnownLimitDigitOrQuoteAfterSentenceEndStaysGlued() {
    XCTAssertEqual(joined([" Конец", "."], ["2026"]), " Конец.2026")
    XCTAssertEqual(joined([" Конец", "."], ["«Да»"]), " Конец.«Да»")
  }
  func testSentenceEndWinsOverOverlapMatch() {
    var sentence = WordBoundarySelector()
    _ = sentence.select(
      tokens: [
        .init(time: 4.24, piece: " тема."), .init(time: 8.8, piece: "адно"),
      ], start: 0, end: 8, hasRightContext: true)
    let next = sentence.select(
      tokens: [.init(time: 8.88, piece: "адно"), .init(time: 8.96, piece: ",")],
      start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(next.tokens.map(\.piece), [" адно", ","])
  }
  func testAbbreviationWithOverlapMatchStaysWhole() {
    var selector = WordBoundarySelector()
    _ = selector.select(
      tokens: [
        .init(time: 7.5, piece: " e"), .init(time: 7.9, piece: "."), .init(time: 8.08, piece: "g"),
      ],
      start: 0, end: 8, hasRightContext: true)
    let next = selector.select(
      tokens: [.init(time: 8.08, piece: "g"), .init(time: 8.2, piece: ".")],
      start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(next.tokens.map(\.piece), ["g", "."])
  }
  func testEmptyPieceDoesNotResetLastEmittedText() {
    XCTAssertEqual(joined([" А", ""], ["Б"]), " А Б")
  }
  func testNewWordBetweenInRightContextBlocksContinuation() {
    var selector = WordBoundarySelector()
    let first = selector.select(
      tokens: [
        .init(time: 7.84, piece: " application"), .init(time: 8.08, piece: " never"),
        .init(time: 8.16, piece: "loses"),
      ], start: 0, end: 8, hasRightContext: true)
    XCTAssertEqual(first.end, 8.08)
    let second = selector.select(
      tokens: [.init(time: 8.16, piece: "loses")], start: 8, end: 16, hasRightContext: false)
    XCTAssertEqual(second.tokens.map(\.piece), [" loses"])
  }
}
