import XCTest

@testable import DictCore

final class OwnVoiceTests: XCTestCase {
  private func system(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
    TranscriptSegment(start: start, end: end, text: text, speakerID: "1", channel: "system")
  }

  private func own(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
    TranscriptSegment(
      start: start, end: end, text: text, speakerID: OwnVoice.provisionalID,
      channel: OwnVoice.channel)
  }

  private func texts(_ parts: [TranscriptSegment]) -> [String] { parts.map(\.text) }

  private func timed(_ start: Double, _ words: [String], step: Double = 0.5) -> TranscriptSegment {
    let items = words.enumerated().map { index, word in
      TimedWord(
        text: " " + word, start: start + Double(index) * step,
        end: start + Double(index + 1) * step)
    }
    return TranscriptSegment(
      start: start, end: start + Double(words.count) * step, text: words.joined(separator: " "),
      speakerID: OwnVoice.provisionalID, channel: OwnVoice.channel, words: items)
  }

  func testExactCopyOfTheSystemSpeechIsAnEcho() {
    let spoken = system(10, 14, "Let us move the release to Friday")
    XCTAssertTrue(
      EchoFilter.remaining(
        of: own(10.4, 14.4, "let us move the release to friday"), system: [spoken]
      )
      .isEmpty)
  }

  func testEchoStaysAnEchoWithPunctuationAndMissingWords() {
    let spoken = system(10, 14, "Let us move the release to Friday, please.")
    XCTAssertTrue(
      EchoFilter.remaining(of: own(10.2, 14, "Let us move the release to Friday"), system: [spoken])
        .isEmpty)
  }

  func testOneMisheardWordInsideAnEchoGoesWithIt() {
    let spoken = system(10, 14, "Let us move the release to Friday")
    XCTAssertTrue(
      EchoFilter.remaining(of: own(10, 14, "Let us move the relief to Friday"), system: [spoken])
        .isEmpty)
  }

  func testOwnSpeechOverOtherSystemSpeechIsKept() {
    let spoken = system(10, 14, "Let us move the release to Friday")
    XCTAssertEqual(
      texts(
        EchoFilter.remaining(
          of: own(10, 14, "No I think Monday works better for us"), system: [spoken])),
      ["No I think Monday works better for us"])
  }

  func testRetellingWithOtherWordsIsKept() {
    let spoken = system(10, 14, "The deadline for the report moves to next week")
    XCTAssertEqual(
      EchoFilter.remaining(of: own(14.5, 18, "So we have more time to finish it"), system: [spoken])
        .count, 1)
  }

  func testWordsOfTheSystemSpeechInAnotherOrderAreKept() {
    let spoken = system(10, 13, "one two three four five")
    XCTAssertEqual(
      texts(EchoFilter.remaining(of: own(10, 13, "five four three two one"), system: [spoken])),
      ["five four three two one"])
  }

  func testShortAnswerIsKeptWhenTheSystemSaidSomethingElse() {
    let spoken = system(10, 14, "Do you agree with the plan")
    XCTAssertEqual(
      texts(EchoFilter.remaining(of: own(14.2, 14.7, "yes"), system: [spoken])), ["yes"])
  }

  func testSameWordsFarOutsideTheWindowAreKept() {
    let spoken = system(10, 14, "Let us move the release to Friday")
    XCTAssertEqual(
      EchoFilter.remaining(of: own(20, 24, "Let us move the release to Friday"), system: [spoken])
        .count, 1)
  }

  func testEchoDelayedByAFewTenthsOfASecondIsFound() {
    let spoken = system(10, 13, "Please send me the notes after the call")
    XCTAssertTrue(
      EchoFilter.remaining(
        of: own(11.2, 14, "Please send me the notes after the call"), system: [spoken]
      ).isEmpty)
  }

  func testEchoOfSeveralSystemSegmentsInOrderIsFound() {
    let parts = [system(10, 12, "First we check the numbers"), system(12, 14, "then we decide")]
    XCTAssertTrue(
      EchoFilter.remaining(
        of: own(10, 14, "first we check the numbers then we decide"), system: parts
      )
      .isEmpty)
  }

  func testNoSystemSpeechMeansNoEcho() {
    XCTAssertEqual(
      texts(EchoFilter.remaining(of: own(1, 2, "hello there"), system: [])), ["hello there"])
  }

  func testOnlyTheEchoedWordsAreDroppedAndTheOwnRemainderStays() {
    let spoken = system(10, 12, "Let us move the")
    let utterance = timed(10, ["let", "us", "move", "the", "no", "wait", "right", "now"])
    let result = EchoFilter.remaining(of: utterance, system: [spoken])
    XCTAssertEqual(texts(result), ["no wait right now"])
    XCTAssertEqual(result[0].start, 12, accuracy: 1e-9)
    XCTAssertEqual(result[0].end, 14, accuracy: 1e-9)
    XCTAssertEqual(result[0].speakerID, OwnVoice.provisionalID)
    XCTAssertEqual(result[0].channel, OwnVoice.channel)
  }

  func testOwnWordsBeforeAndAfterTheEchoStayAsSeparateParts() {
    let spoken = system(12, 14, "send me the notes")
    let utterance = timed(
      10, ["well", "okay", "then", "send", "me", "the", "notes", "thanks", "a", "lot"])
    XCTAssertEqual(
      texts(EchoFilter.remaining(of: utterance, system: [spoken])),
      ["well okay then", "thanks a lot"])
  }

  func testAMisheardWordAtTheEdgeOfAnEchoGoesWithTheEcho() {
    let spoken = system(10, 11.5, "plan already ready")
    XCTAssertTrue(
      EchoFilter.remaining(of: timed(10, ["clan", "already", "ready"]), system: [spoken]).isEmpty)
    XCTAssertTrue(
      EchoFilter.remaining(of: timed(10, ["already", "ready", "clan"]), system: [spoken]).isEmpty)
    XCTAssertTrue(
      EchoFilter.remaining(of: timed(10, ["so", "clan", "already", "ready"]), system: [spoken])
        .isEmpty)
    XCTAssertEqual(
      texts(
        EchoFilter.remaining(
          of: timed(10, ["so", "I", "think", "already", "ready"]), system: [spoken])),
      ["so I think"])
  }

  func testAShortOwnUtteranceThatNoEchoTouchesIsKept() {
    let spoken = system(10, 11.5, "plan already ready")
    XCTAssertEqual(
      texts(EchoFilter.remaining(of: timed(10, ["clan", "tomorrow"]), system: [spoken])),
      ["clan tomorrow"])
  }

  func testTheReferenceFindsTheSameSegmentsAsAFullScan() {
    var state: UInt64 = 7
    func next(_ limit: Int) -> Double {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Double(Int((state >> 33) % UInt64(limit)))
    }
    let segments = (0..<300).map { _ -> TranscriptSegment in
      let start = next(2_000) / 2
      return system(start, start + next(40) / 4, "w")
    }
    var reference = EchoFilter.Reference()
    reference.add(Array(segments[0..<100]))
    reference.add(Array(segments[100...]))
    for probe in stride(from: 0.0, to: 1_000, by: 7.5) {
      let query = own(probe, probe + 2, "x")
      let expected = segments.filter {
        $0.end > query.start - EchoFilter.window && $0.start < query.end + EchoFilter.window
      }
      let found = reference.nearby(query)
      XCTAssertEqual(
        found.map { [$0.start, $0.end] }.sorted { $0.lexicographicallyPrecedes($1) },
        expected.map { [$0.start, $0.end] }.sorted { $0.lexicographicallyPrecedes($1) })
    }
  }

  func testSingleMatchingWordIsKeptWithoutTimeOverlap() {
    let spoken = system(10, 12, "yes we can do it")
    XCTAssertEqual(
      texts(EchoFilter.remaining(of: timed(11.5, ["yes"]), system: [spoken])), ["yes"])
  }

  func testSingleMatchingWordWithinTheTimeToleranceIsAnEcho() {
    let spoken = system(10, 12, "yes we can do it")
    XCTAssertTrue(
      EchoFilter.remaining(of: timed(10.6, ["yes"], step: 0.3), system: [spoken]).isEmpty)
    XCTAssertTrue(
      EchoFilter.remaining(of: timed(10.0, ["yes"], step: 0.3), system: [spoken]).isEmpty)
  }

  func testTokensAreCutIntoUtterancesAtPauses() {
    let tokens = [
      RecognizedToken(time: 1.0, piece: " hello"), RecognizedToken(time: 1.4, piece: " there"),
      RecognizedToken(time: 3.0, piece: " how"), RecognizedToken(time: 3.3, piece: " are"),
      RecognizedToken(time: 3.6, piece: " you"),
    ]
    let result = OwnVoice.utterances(tokens: tokens, windowEnd: 8)
    XCTAssertEqual(result.map(\.text), ["hello there", "how are you"])
    XCTAssertEqual(result.map(\.speakerID), ["mic", "mic"])
    XCTAssertEqual(result.map(\.channel), ["microphone", "microphone"])
    XCTAssertEqual(result[0].start, 1.0)
    XCTAssertEqual(result[0].end, 1.65, accuracy: 1e-9)
    XCTAssertEqual(result[1].start, 3.0)
  }

  func testUtteranceDoesNotEndAfterTheWindow() {
    let result = OwnVoice.utterances(
      tokens: [RecognizedToken(time: 7.9, piece: " done")], windowEnd: 8)
    XCTAssertEqual(result.first?.end, 8)
  }

  func testNoTokensGiveNoUtterances() {
    XCTAssertTrue(OwnVoice.utterances(tokens: [], windowEnd: 8).isEmpty)
  }

  func testOwnUtteranceWaitsUntilTheSystemTrackPassedIt() {
    var merger = OwnVoiceMerger()
    XCTAssertTrue(merger.addOwn([own(10, 12, "my own words")]).isEmpty)
    XCTAssertTrue(merger.addSystem([], until: 13).isEmpty)
    XCTAssertEqual(merger.addSystem([], until: 13.5).map(\.text), ["my own words"])
    XCTAssertTrue(merger.addSystem([], until: 20).isEmpty)
  }

  func testEchoIsDroppedAndOwnSpeechIsKeptLive() {
    var merger = OwnVoiceMerger()
    _ = merger.addSystem([system(10, 14, "Let us move the release to Friday")], until: 17)
    let released = merger.addOwn([
      own(10.3, 14.3, "let us move the release to friday"),
      own(14.5, 15.5, "agreed thanks"),
    ])
    XCTAssertEqual(released.map(\.text), ["agreed thanks"])
  }

  func testFinalHasTheOwnUtterancesThatWereShownAndTheWaitingOnes() async {
    var merger = OwnVoiceMerger()
    _ = merger.addSystem([system(0, 4, "Welcome everyone")], until: 8)
    let shown = merger.addOwn([own(5, 6, "Hello all")])
    XCTAssertEqual(shown.count, 1)
    XCTAssertTrue(merger.addOwn([own(9, 10, "Let me start")]).isEmpty)
    let final = [system(0, 4, "Welcome everyone"), system(11, 14, "Please go ahead")]
    let result = await merger.finalize(system: final)
    XCTAssertEqual(
      result.map(\.text), ["Welcome everyone", "Hello all", "Let me start", "Please go ahead"])
  }

  func testFinalChecksWaitingUtterancesAgainstTheFinalSystemSegments() async {
    var merger = OwnVoiceMerger()
    XCTAssertTrue(merger.addOwn([own(9, 12, "see you on friday then")]).isEmpty)
    let result = await merger.finalize(system: [system(9, 12, "See you on Friday then")])
    XCTAssertEqual(result.map(\.speakerID), ["1"])
  }

  func testWithoutOwnVoiceTheFinalSegmentsAreExactlyTheSystemOnes() async {
    var merger = OwnVoiceMerger()
    let final = [system(5, 6, "later"), system(1, 2, "earlier")]
    _ = merger.addSystem(final, until: 9)
    let result = await merger.finalize(system: final)
    XCTAssertEqual(result, final)
  }

  func testFinalBringsBackOwnSpeechThatTheLiveCheckDroppedByMistake() async {
    var merger = OwnVoiceMerger()
    _ = merger.addSystem([system(10, 14, "let us move")], until: 20)
    let live = merger.addOwn([own(12.2, 13.7, "let us move")])
    XCTAssertTrue(live.isEmpty)
    let result = await merger.finalize(system: [
      system(10, 11, "let us move"), system(15, 16, "ok"),
    ])
    XCTAssertEqual(
      result.filter { $0.speakerID == OwnVoice.provisionalID }.map(\.text), ["let us move"])
  }

  func testFinalRemovesAnEchoThatWasShownLiveAsMe() async {
    var merger = OwnVoiceMerger()
    let live = merger.addSystem([], until: 30)
    XCTAssertTrue(live.isEmpty)
    let shown = merger.addOwn([own(10, 12, "see you on friday")])
    XCTAssertEqual(shown.count, 1)
    let result = await merger.finalize(system: [system(10, 12, "See you on Friday")])
    XCTAssertEqual(result.map(\.speakerID), ["1"])
  }

  func testPartialFinalKeepsTheOwnUtterancesThatWereWaiting() async {
    var merger = OwnVoiceMerger()
    _ = merger.addSystem([system(0, 4, "Welcome everyone")], until: 6)
    XCTAssertTrue(merger.addOwn([own(9, 10, "Let me start")]).isEmpty)
    let result = await merger.finalizePartial()
    XCTAssertEqual(result.map(\.text), ["Welcome everyone", "Let me start"])
  }
}
