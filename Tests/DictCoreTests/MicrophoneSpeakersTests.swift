import XCTest

@testable import DictCore

final class MicrophoneSpeakersTests: XCTestCase {
  private func segment(_ start: Double, _ end: Double, _ speaker: String?, _ text: String = "x")
    -> TranscriptSegment
  {
    TranscriptSegment(
      start: start, end: end, text: text, speakerID: speaker, channel: OwnVoice.channel,
      words: [TimedWord(text: " " + text, start: start, end: end)])
  }

  func testSlotNamesAndTheMicrophoneSlotTest() {
    XCTAssertEqual(MicrophoneSpeakers.slotID(2), "mic-2")
    XCTAssertTrue(MicrophoneSpeakers.isMicrophoneSlot("me"))
    XCTAssertTrue(MicrophoneSpeakers.isMicrophoneSlot("mic-3"))
    XCTAssertFalse(MicrophoneSpeakers.isMicrophoneSlot("1"))
    XCTAssertFalse(MicrophoneSpeakers.isMicrophoneSlot(nil))
  }

  func testOneClusterIsMeEvenWithoutASampleAndTakesTheWordsWithoutACluster() {
    let result = MicrophoneSpeakers.assign(
      [segment(0, 2, "4"), segment(3, 4, nil), segment(5, 6, "4")], ownerSimilarity: [:],
      hasOwnerSample: false)
    XCTAssertEqual(result.map(\.speakerID), ["me", "me", "me"])
  }

  func testWithASampleAloneClusterIsMeOnlyWhenItMatchesAndWordsWithoutAClusterFollow() {
    let segments = [segment(0, 4, "1"), segment(5, 6, nil)]
    XCTAssertEqual(
      MicrophoneSpeakers.assign(segments, ownerSimilarity: ["1": 0.8], hasOwnerSample: true)
        .map(\.speakerID), ["me", "me"])
    XCTAssertEqual(
      MicrophoneSpeakers.assign(segments, ownerSimilarity: [:], hasOwnerSample: true)
        .map(\.speakerID), ["mic-1", nil])
    XCTAssertEqual(
      MicrophoneSpeakers.assign([segment(0, 2, nil)], ownerSimilarity: [:], hasOwnerSample: true)
        .map(\.speakerID), [nil])
    XCTAssertEqual(
      MicrophoneSpeakers.assign([segment(0, 2, nil)], ownerSimilarity: [:], hasOwnerSample: false)
        .map(\.speakerID), [nil])
  }

  func testWordsWithoutAClusterStayOpenWhenAnotherClusterIsOnTheTrack() {
    let segments = [segment(0, 4, "1"), segment(5, 9, "2"), segment(10, 11, nil)]
    XCTAssertEqual(
      MicrophoneSpeakers.assign(segments, ownerSimilarity: ["1": 0.8], hasOwnerSample: true)
        .map(\.speakerID), ["me", "mic-1", nil])
  }

  func testTheMeetingEndNeedsAMatchForALoneClusterOnlyWhenThereIsASample() async {
    for (hasSample, expected) in [(true, "mic-1"), (false, "me")] {
      var merger = OwnVoiceMerger()
      merger.replaceOwn(
        .init(
          segments: [segment(0, 5, "7")], ownerSimilarity: [:], hasOwnerSample: hasSample))
      let final = await merger.finalize(system: [])
      XCTAssertEqual(final.map(\.speakerID), [expected], "sample: \(hasSample)")
    }
  }

  func testSeveralClustersWithoutASampleAreSlotsInOrderOfFirstAppearance() {
    let result = MicrophoneSpeakers.assign(
      [segment(0, 4, "5"), segment(5, 9, "2"), segment(10, 14, "5"), segment(15, 16, nil)],
      ownerSimilarity: [:], hasOwnerSample: false)
    XCTAssertEqual(result.map(\.speakerID), ["mic-1", "mic-2", "mic-1", nil])
  }

  func testTheClusterThatMatchesTheOwnerIsMeAndTheSlotsSkipIt() {
    let segments = [segment(0, 4, "1"), segment(5, 9, "2"), segment(10, 14, "3")]
    let result = MicrophoneSpeakers.assign(
      segments, ownerSimilarity: ["2": 0.8], hasOwnerSample: true)
    XCTAssertEqual(result.map(\.speakerID), ["mic-1", "me", "mic-2"])
  }

  func testWhenSeveralClustersMatchOnlyTheBestIsMeAndAnEqualScoreGoesToTheEarlier() {
    let segments = [segment(0, 4, "1"), segment(5, 9, "2"), segment(10, 14, "3")]
    XCTAssertEqual(
      MicrophoneSpeakers.assign(
        segments, ownerSimilarity: ["1": 0.7, "3": 0.9], hasOwnerSample: true
      ).map(\.speakerID),
      ["mic-1", "mic-2", "me"])
    XCTAssertEqual(
      MicrophoneSpeakers.assign(
        segments, ownerSimilarity: ["2": 0.7, "3": 0.7], hasOwnerSample: true
      ).map(\.speakerID),
      ["mic-1", "me", "mic-2"])
  }

  func testTextTimesChannelAndWordsStayAsTheyWere() {
    let before = segment(1, 2, "7", "hello")
    let after = MicrophoneSpeakers.assign(
      [before, segment(3, 4, "8")], ownerSimilarity: [:], hasOwnerSample: false)[0]
    XCTAssertEqual([after.start, after.end], [1, 2])
    XCTAssertEqual(
      [after.text, after.channel ?? "", after.words.first?.text ?? ""],
      ["hello", OwnVoice.channel, " hello"])
  }

  func testAnEchoClusterTakesNoSlotAndTheOwnerAloneStaysMe() async {
    var merger = OwnVoiceMerger()
    let system = [
      TranscriptSegment(start: 0, end: 4, text: "let us move on", speakerID: "1", channel: "system")
    ]
    let echo = TranscriptSegment(
      start: 0, end: 4, text: "let us move on", speakerID: "9", channel: OwnVoice.channel,
      words: [" let", " us", " move", " on"].enumerated().map {
        TimedWord(text: $1, start: Double($0), end: Double($0) + 1)
      })
    let mine = segment(10, 14, "3", "see you")
    merger.replaceOwn(.init(segments: [echo, mine], ownerSimilarity: [:], hasOwnerSample: false))
    let final = await merger.finalize(system: system)
    XCTAssertEqual(final.filter { $0.channel == OwnVoice.channel }.map(\.speakerID), ["me"])
    XCTAssertEqual(final.filter { $0.speakerID == "1" }.count, 1)
  }

  func testAnEchoWithAMisheardWordMakesNoSlotAndTheOnlyRealVoiceStaysMe() async {
    var merger = OwnVoiceMerger()
    let system = [
      TranscriptSegment(
        start: 0, end: 3, text: "plan already ready", speakerID: "1", channel: "system")
    ]
    let echo = TranscriptSegment(
      start: 0, end: 3, text: "clan already ready", speakerID: "9", channel: OwnVoice.channel,
      words: [" clan", " already", " ready"].enumerated().map {
        TimedWord(text: $1, start: Double($0), end: Double($0) + 1)
      })
    merger.replaceOwn(
      .init(
        segments: [echo, segment(10, 20, "3", "see you")], ownerSimilarity: [:],
        hasOwnerSample: false))
    let final = await merger.finalize(system: system)
    let own = final.filter { $0.channel == OwnVoice.channel }
    XCTAssertEqual(own.map(\.speakerID), ["me"])
    XCTAssertEqual(own.map(\.text), ["see you"])
  }

  func testWithoutADiarizedResultTheLiveUtterancesKeepTheProvisionalLabel() async {
    var merger = OwnVoiceMerger()
    _ = merger.addOwn([
      TranscriptSegment(
        start: 5, end: 6, text: "yes", speakerID: OwnVoice.provisionalID,
        channel: OwnVoice.channel)
    ])
    let final = await merger.finalize(system: [])
    XCTAssertEqual(final.map(\.speakerID), ["mic"])
  }

  func testTheProvisionalLabelIsAMicrophoneSpeakerButNotTheOwner() {
    XCTAssertTrue(MicrophoneSpeakers.isMicrophoneSlot(OwnVoice.provisionalID))
    XCTAssertNotEqual(OwnVoice.provisionalID, OwnVoice.speakerID)
  }

  func testAClusterWithLittleSpeechTakesNoSlotAndDoesNotCountAsAVoice() {
    let result = MicrophoneSpeakers.assign(
      [segment(0, 10, "1"), segment(20, 21, "2"), segment(30, 31, nil)], ownerSimilarity: [:],
      hasOwnerSample: false)
    XCTAssertEqual(result.map(\.speakerID), ["me", nil, "me"])
  }

  func testTheSlotNumbersSkipAClusterThatIsTooSmall() {
    let result = MicrophoneSpeakers.assign(
      [segment(0, 5, "1"), segment(6, 7, "2"), segment(8, 13, "3")], ownerSimilarity: [:],
      hasOwnerSample: false)
    XCTAssertEqual(result.map(\.speakerID), ["mic-1", nil, "mic-2"])
  }

  func testTheTimeOfAnEchoDoesNotCountForTheSizeOfACluster() async {
    var merger = OwnVoiceMerger()
    let system = [
      TranscriptSegment(
        start: 0, end: 4, text: "let us move on", speakerID: "1", channel: "system")
    ]
    let echo = TranscriptSegment(
      start: 0, end: 4, text: "let us move on", speakerID: "9", channel: OwnVoice.channel,
      words: [" let", " us", " move", " on"].enumerated().map {
        TimedWord(text: $1, start: Double($0), end: Double($0) + 1)
      })
    let tail = segment(6, 7, "9", "sure")
    let mine = segment(10, 20, "3", "see you tomorrow")
    merger.replaceOwn(
      .init(segments: [echo, tail, mine], ownerSimilarity: [:], hasOwnerSample: false))
    let final = await merger.finalize(system: system)
    let own = final.filter { $0.channel == OwnVoice.channel }
    XCTAssertEqual(own.map(\.speakerID), [nil, "me"])
  }

  func testTheOwnerIsMeasuredOnTheAudioThatIsLeftAfterTheEcho() async throws {
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: [[1, 0, 0]])])
    let vectors: [Double: [Float]] = [0: [1, 0, 0], 10: [0, 1, 0], 20: [0.9, 0.44, 0]]
    let system = [
      TranscriptSegment(
        start: 0, end: 4, text: "let us move on", speakerID: "1", channel: "system")
    ]
    let echo = TranscriptSegment(
      start: 0, end: 4, text: "let us move on", speakerID: "A", channel: OwnVoice.channel,
      words: [" let", " us", " move", " on"].enumerated().map {
        TimedWord(text: $1, start: Double($0), end: Double($0) + 1)
      })
    let raw = [echo, segment(10, 14, "A", "see you"), segment(20, 24, "B", "hello there")]
    let final = MicrophoneSpeakers.Final(segments: raw) { segments in
      MicrophoneSpeakers.ownerSimilarity(segments: segments, matcher: matcher) {
        vectors[$0[0].start]
      }
    }
    let before = MicrophoneSpeakers.ownerSimilarity(segments: raw, matcher: matcher) {
      vectors[$0[0].start]
    }
    XCTAssertGreaterThan(try XCTUnwrap(before["A"]), try XCTUnwrap(before["B"]))

    var merger = OwnVoiceMerger()
    merger.replaceOwn(final)
    let result = await merger.finalize(system: system)
    let own = result.filter { $0.channel == OwnVoice.channel }
    XCTAssertEqual(own.map(\.speakerID), ["mic-1", "me"])
    XCTAssertEqual(own.map(\.start), [10, 20])
  }

  func testOwnerSimilarityUsesTheProfileThresholdAndReturnsMatchedClustersOnly() throws {
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: [[1, 0, 0]])])
    let segments = [segment(0, 3, "1"), segment(4, 7, "2"), segment(8, 11, "3")]
    let vectors: [Double: [Float]] = [0: [1, 0.1, 0], 4: [0, 1, 0], 8: [1, 0, 0]]
    var asked: [Double] = []
    let result = MicrophoneSpeakers.ownerSimilarity(segments: segments, matcher: matcher) {
      asked.append($0[0].start)
      return vectors[$0[0].start]
    }
    XCTAssertEqual(Set(result.keys), ["1", "3"])
    XCTAssertEqual(try XCTUnwrap(result["1"]), 0.995, accuracy: 0.001)
    XCTAssertEqual(asked, [0, 4, 8])
  }

  func testAClusterWithTooLittleSpeechIsNeverTheOwner() throws {
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: [[1, 0, 0]])])
    let segments = [segment(0, 2, "1"), segment(4, 8, "2")]
    var asked: [Double] = []
    let found = MicrophoneSpeakers.matchingOwnerCluster(segments: segments, matcher: matcher) {
      asked.append($0[0].start)
      return [1, 0, 0]
    }
    XCTAssertEqual(found, "2")
    XCTAssertEqual(asked, [4])
  }

  func testTheOwnerClusterIsTheBestMatchAndTiesGoToTheFirstCluster() throws {
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: [[1, 0, 0]])])
    let segments = [segment(0, 4, "b"), segment(5, 9, "a")]
    let tie = MicrophoneSpeakers.matchingOwnerCluster(segments: segments, matcher: matcher) { _ in
      [1, 0, 0]
    }
    XCTAssertEqual(tie, "b")
    let better = MicrophoneSpeakers.matchingOwnerCluster(segments: segments, matcher: matcher) {
      $0[0].start == 0 ? [1, 0.3, 0] : [1, 0.05, 0]
    }
    XCTAssertEqual(better, "a")
  }

  func testAReplyShorterThanTheMinimumIsNotCompared() throws {
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: [[1, 0]])])
    var asked = 0
    let result = MicrophoneSpeakers.ownerSimilarity(
      segments: [segment(0, 0.5, "1")], matcher: matcher
    ) { _ in
      asked += 1
      return [1, 0]
    }
    XCTAssertTrue(result.isEmpty)
    XCTAssertEqual(asked, 0)
  }

  func testTheShortPartsOfAClusterAreJoinedIntoPiecesInTimeOrder() throws {
    let matcher = try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: [[1, 0]])])
    var asked: [[Double]] = []
    let one = (0..<8).map { segment(Double($0) * 10, Double($0) * 10 + 1.5, "1") }
    let two = (0..<3).map { segment(Double($0) * 10 + 5, Double($0) * 10 + 6.5, "2") }
    _ = MicrophoneSpeakers.ownerSimilarity(
      segments: (one + two).shuffled(), matcher: matcher
    ) { parts in
      asked.append(parts.map(\.start))
      return [1, 0]
    }
    XCTAssertEqual(asked, [[0, 10, 20, 30], [40, 50, 60, 70], [5, 15, 25]])
  }

  func testAShortRestJoinsThePieceBeforeItAndAClusterWithOnlyARestIsOnePiece() {
    let parts = [
      segment(0, 3, "1"), segment(10, 13, "1"), segment(20, 21, "1"), segment(30, 32, "2"),
    ]
    let pieces = MicrophoneSpeakers.pieces(of: parts)
    XCTAssertEqual(pieces.map(\.speaker), ["1", "2"])
    XCTAssertEqual(pieces[0].parts.map(\.start), [0, 10, 20])
    XCTAssertEqual(pieces[1].parts.map(\.start), [30])
  }

  func testTheSummaryHasSecondsAndSharesOnly() {
    let system = [
      TranscriptSegment(start: 0, end: 4, text: "a b", speakerID: "1", channel: "system")
    ]
    let echo = TranscriptSegment(
      start: 0, end: 4, text: "a b", speakerID: "9", channel: OwnVoice.channel,
      words: [TimedWord(text: " a", start: 0, end: 2), TimedWord(text: " b", start: 2, end: 4)])
    let final = MicrophoneSpeakers.Final(
      segments: [echo, segment(10, 20, "1"), segment(30, 40, "2")], ownerSimilarity: ["2": 0.8],
      hasOwnerSample: true)
    let summary = MicrophoneSpeakers.summary(
      of: final, ownerSimilarity: ["2": 0.8], system: system)
    XCTAssertEqual(summary.clusters.map(\.cluster), ["9", "1", "2"])
    XCTAssertEqual(summary.clusters.map(\.assigned), ["echo", "mic-1", "me"])
    XCTAssertEqual(summary.rawSeconds, 24)
    XCTAssertEqual(summary.echoSeconds, 4)
    XCTAssertEqual(summary.keptSeconds, 20)
    XCTAssertEqual(summary.meSeconds, 10)
    XCTAssertEqual(summary.secondsLeftMe, 10)
    XCTAssertEqual(summary.clusters[2].shareOfKept, 0.5, accuracy: 1e-9)
  }

  func testAnExplicitChannelDecidesAndTheLabelOnlyFillsInForSegmentsWithoutOne() {
    func segment(_ channel: String?) -> TranscriptSegment {
      TranscriptSegment(start: 0, end: 1, text: "x", speakerID: "mic-1", channel: channel)
    }
    XCTAssertFalse(MicrophoneSpeakers.isMicrophone("mic-1", in: [segment("system")]))
    XCTAssertTrue(MicrophoneSpeakers.isMicrophone("mic-1", in: [segment("microphone")]))
    XCTAssertTrue(MicrophoneSpeakers.isMicrophone("mic-1", in: [segment(nil)]))
    XCTAssertFalse(
      MicrophoneSpeakers.isMicrophone(
        "1", in: [TranscriptSegment(start: 0, end: 1, text: "x", speakerID: "1", channel: nil)]))
  }
}
