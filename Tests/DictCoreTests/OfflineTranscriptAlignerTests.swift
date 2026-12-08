import XCTest

@testable import DictCore

final class OfflineTranscriptAlignerTests: XCTestCase {
  func testMonologueAcrossASRWindowsIsOneSpeaker() {
    let tokens: [RecognizedToken] = [
      .init(time: 0.2, piece: " You"), .init(time: 0.65, piece: " should"),
      .init(time: 1.0, piece: " tell"), .init(time: 1.32, piece: " a"),
      .init(time: 1.48, piece: " story."), .init(time: 8.1, piece: " I"),
      .init(time: 8.32, piece: " don't"), .init(time: 8.69, piece: " care."),
    ]
    let turns = [
      SpeakerTurn(id: "talker", start: 0.1, end: 8.0),
      SpeakerTurn(id: "talker", start: 8.0, end: 9.3),
    ]
    let result = OfflineTranscriptAligner().align(tokens: tokens, turns: turns, duration: 10)
    XCTAssertTrue(result.allSatisfy { $0.speakerID == "1" })
    XCTAssertEqual(
      result.map(\.text).joined(separator: " "),
      "You should tell a story. I don't care.")
  }

  func testRealSpeakerTransitionAndStableReturningSpeaker() {
    let tokens = [
      RecognizedToken(time: 0.2, piece: " One."),
      RecognizedToken(time: 2.2, piece: " Two."),
      RecognizedToken(time: 4.2, piece: " Back."),
    ]
    let turns = [
      SpeakerTurn(id: "a", start: 0, end: 1),
      SpeakerTurn(id: "b", start: 2, end: 3),
      SpeakerTurn(id: "a", start: 4, end: 5),
    ]
    let result = OfflineTranscriptAligner().align(tokens: tokens, turns: turns, duration: 6)
    XCTAssertEqual(result.map(\.speakerID), ["1", "2", "1"])
  }

  func testNoSpeakerModeDoesNotInventSpeakersOrChangeWords() {
    let result = OfflineTranscriptAligner().align(
      tokens: [
        .init(time: 0, piece: " hello"), .init(time: 0.4, piece: "world"),
        .init(time: 1, piece: " next"),
      ], turns: [], duration: 2, useSpeakers: false)
    XCTAssertEqual(result.map(\.text), ["helloworld next"])
    XCTAssertTrue(result.allSatisfy { $0.speakerID == nil })
  }

  func testOverlappingSpeakersRemainUnknownRatherThanRandomlyAssigned() {
    let result = OfflineTranscriptAligner().align(
      tokens: [.init(time: 1.0, piece: " Both")],
      turns: [
        SpeakerTurn(id: "a", start: 0, end: 3),
        SpeakerTurn(id: "b", start: 0, end: 3),
      ], duration: 3)
    XCTAssertNil(result.first?.speakerID)
  }

  func testOverlapBetweenMatchingNeighborsRemainsUnassigned() {
    let output = meetingAligner.detailedAlignment(
      tokens: [
        .init(time: 0.2, piece: " One"),
        .init(time: 1.0, piece: " Both"),
        .init(time: 1.8, piece: " One"),
      ],
      turns: [
        .init(id: "1", start: 0, end: 3),
        .init(id: "2", start: 0.88, end: 1.67),
      ], duration: 3)
    XCTAssertNil(output.words[1].assignedSpeaker)
    XCTAssertEqual(output.words[1].reason, "ambiguous_overlap")
  }

  func testInvalidIntervalsIgnored() {
    let segments = OfflineTranscriptAligner().align(
      tokens: [.init(time: 1, piece: " Test")],
      turns: [
        .init(id: "a", start: .nan, end: 4),
        .init(id: "b", start: 0, end: .infinity),
      ], duration: 4)
    XCTAssertNil(segments.first?.speakerID)
  }

  func testShortSpeakerChangeWithStrongEvidenceIsPreserved() {
    let result = OfflineTranscriptAligner().align(
      tokens: [
        .init(time: 0.5, piece: " Main."),
        .init(time: 2.3, piece: " Yes."),
        .init(time: 3.5, piece: " Main."),
      ],
      turns: [
        .init(id: "a", start: 0, end: 2),
        .init(id: "b", start: 2.1, end: 3.1),
        .init(id: "a", start: 3.3, end: 4.5),
      ], duration: 5)
    XCTAssertEqual(result.map(\.speakerID), ["1", "2", "1"])
  }

  private var meetingAligner: OfflineTranscriptAligner {
    var settings = OfflineTranscriptAligner.Settings()
    settings.renumberSpeakers = false
    return OfflineTranscriptAligner(settings: settings)
  }

  func testMeetingModePreservesSlotIDs() {
    let result = meetingAligner.align(
      tokens: [.init(time: 0.2, piece: " One."), .init(time: 2.2, piece: " Two.")],
      turns: [.init(id: "3", start: 0, end: 1), .init(id: "1", start: 2, end: 3)],
      duration: 4)
    XCTAssertEqual(result.map(\.speakerID), ["3", "1"])
  }

  func testTokenJustBeforeATurnGetsItsSpeaker() {
    // No speaker interval covers the word onset at 0.95 s.
    let output = meetingAligner.detailedAlignment(
      tokens: [.init(time: 0.95, piece: " Hello"), .init(time: 1.3, piece: " there.")],
      turns: [.init(id: "2", start: 1.0, end: 2.0)], duration: 3)
    XCTAssertEqual(output.words.map(\.assignedSpeaker), ["2", "2"])
    XCTAssertEqual(output.segments.map(\.speakerID), ["2"])
  }

  func testEqualOverlapLeavesSpeakerUnknown() {
    let output = meetingAligner.detailedAlignment(
      tokens: [.init(time: 1.0, piece: " Both")],
      turns: [.init(id: "1", start: 0, end: 3), .init(id: "2", start: 0, end: 3)],
      duration: 3)
    XCTAssertNil(output.words.first?.assignedSpeaker)
    XCTAssertEqual(output.words.first?.reason, "ambiguous_overlap")
  }

  private func align(
    middle: [Double], turns: [SpeakerTurn], leftTime: Double = 0.5, rightTime: Double
  ) -> OfflineTranscriptAligner.Result {
    let tokens =
      [RecognizedToken(time: leftTime, piece: " Left")]
      + middle.map { RecognizedToken(time: $0, piece: " uh") }
      + [RecognizedToken(time: rightTime, piece: " Right")]
    return meetingAligner.detailedAlignment(tokens: tokens, turns: turns, duration: 8)
  }

  func testUnnamedPieceBetweenOneSpeakerJoinsThatSpeaker() {
    let output = align(
      middle: [1.6, 1.9],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "1", start: 2.7, end: 4)],
      rightTime: 2.8)
    XCTAssertEqual(output.segments.map(\.speakerID), ["1", "1", "1"])
    XCTAssertEqual(output.segments.map(\.text), ["Left", "uh uh", "Right"])
    XCTAssertEqual(output.words.map(\.assignedSpeaker), ["1", "1", "1", "1"])
    XCTAssertEqual(output.words[1].reason, "bridged_unnamed_piece")
  }

  func testUnnamedPieceBetweenTwoSpeakersStaysUnnamed() {
    let output = align(
      middle: [1.6, 1.9],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "2", start: 2.7, end: 4)],
      rightTime: 2.8)
    XCTAssertEqual(output.segments.map(\.speakerID), ["1", nil, "2"])
  }

  func testUnnamedPieceLongerThanTwoSecondsStaysUnnamed() {
    let output = align(
      middle: [1.6, 2.2, 2.8, 3.4, 4.0],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "1", start: 4.9, end: 6)],
      rightTime: 5.0)
    XCTAssertEqual(output.segments.map(\.speakerID), ["1", nil, "1"])
  }

  func testUnnamedPieceJustWithinTwoSecondsJoinsTheSpeaker() {
    let output = align(
      middle: [1.6, 2.2, 2.8, 3.0],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "1", start: 4.0, end: 6)],
      rightTime: 4.1)
    XCTAssertTrue(output.segments.allSatisfy { $0.speakerID == "1" })
  }

  func testUnnamedPieceAfterALongPauseStaysUnnamed() {
    let output = align(
      middle: [2.4],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "1", start: 3.4, end: 5)],
      rightTime: 3.5)
    XCTAssertEqual(output.segments.map(\.speakerID), ["1", nil, "1"])
  }

  func testUnnamedPieceBeforeALongPauseStaysUnnamed() {
    let output = align(
      middle: [1.6],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "1", start: 3.6, end: 5)],
      rightTime: 3.7)
    XCTAssertEqual(output.segments.map(\.speakerID), ["1", nil, "1"])
  }

  func testUnnamedPieceWithNoPauseOnEitherSideStaysUnnamed() {
    let output = align(
      middle: [0.9, 1.1],
      turns: [.init(id: "1", start: 0, end: 0.6), .init(id: "1", start: 1.8, end: 3)],
      rightTime: 1.65)
    XCTAssertEqual(output.segments.map(\.speakerID), ["1", nil, "1"])
  }

  func testUnnamedPieceWithAPauseAfterItJoinsTheSpeaker() {
    let output = align(
      middle: [0.9, 1.1],
      turns: [.init(id: "1", start: 0, end: 0.6), .init(id: "1", start: 1.95, end: 3)],
      rightTime: 1.8)
    XCTAssertTrue(output.segments.allSatisfy { $0.speakerID == "1" })
  }

  func testUnnamedPieceWithAPauseBeforeItJoinsTheSpeaker() {
    let output = align(
      middle: [1.4, 1.6],
      turns: [.init(id: "1", start: 0, end: 0.6), .init(id: "1", start: 2.3, end: 3)],
      rightTime: 2.15)
    XCTAssertTrue(output.segments.allSatisfy { $0.speakerID == "1" })
  }

  func testUnnamedPieceAtTheStartOrTheEndStaysUnnamed() {
    let tokens = [
      RecognizedToken(time: 0.2, piece: " Start"), RecognizedToken(time: 1.6, piece: " One"),
      RecognizedToken(time: 3.8, piece: " End"),
    ]
    let output = meetingAligner.detailedAlignment(
      tokens: tokens, turns: [.init(id: "1", start: 1.4, end: 2.4)], duration: 5)
    XCTAssertEqual(output.segments.map(\.speakerID), [nil, "1", nil])
  }

  func testRecordingWithoutAnySpeakerIsNotInvented() {
    let output = meetingAligner.detailedAlignment(
      tokens: [.init(time: 0.5, piece: " One"), .init(time: 1.0, piece: " two")],
      turns: [], duration: 3)
    XCTAssertEqual(output.segments.map(\.speakerID), [nil])
  }

  func testNoSpeakerModeNeverBridges() {
    let output = meetingAligner.detailedAlignment(
      tokens: [.init(time: 0.5, piece: " One"), .init(time: 1.0, piece: " two")],
      turns: [.init(id: "1", start: 0, end: 3)], duration: 3, useSpeakers: false)
    XCTAssertEqual(output.segments.map(\.speakerID), [nil])
  }

  func testOverlongPieceIsNotJoinedAfterStabilizeCutsItsEdge() {
    let output = align(
      middle: [1.05, 1.65, 2.25, 2.85],
      turns: [.init(id: "1", start: 0, end: 0.6), .init(id: "1", start: 3.8, end: 5)],
      leftTime: 0.3, rightTime: 3.9)
    XCTAssertEqual(output.words.map(\.assignedSpeaker), ["1", "1", nil, nil, nil, "1"])
  }

  func testSingleUnnamedWordWithNoPauseIsStillTakenByTheOlderRule() {
    let output = align(
      middle: [0.9],
      turns: [.init(id: "1", start: 0, end: 0.6), .init(id: "1", start: 1.6, end: 3)],
      rightTime: 1.45)
    XCTAssertEqual(output.words.map(\.assignedSpeaker), ["1", "1", "1"])
    XCTAssertEqual(output.words[1].reason, "bridged_same_speaker")
  }

  func testPauseOfExactlyOneSecondIsAllowed() {
    let output = align(
      middle: [2.24],
      turns: [.init(id: "1", start: 0.3, end: 1.0), .init(id: "1", start: 3.1, end: 4)],
      leftTime: 0.69, rightTime: 3.2)
    XCTAssertEqual(output.words.map(\.assignedSpeaker), ["1", "1", "1"])
    XCTAssertEqual(output.words[1].reason, "bridged_unnamed_piece")
  }

  func testPieceOfExactlyTwoSecondsIsAllowed() {
    let output = align(
      middle: [1.6, 2.2, 2.8, 3.05],
      turns: [.init(id: "1", start: 0, end: 1.2), .init(id: "1", start: 4.0, end: 6)],
      rightTime: 4.1)
    XCTAssertEqual(output.words.map(\.assignedSpeaker), Array(repeating: "1", count: 6))
  }

  func testPauseOfExactlyATenthOfASecondIsEnough() {
    let output = align(
      middle: [0.9, 1.0],
      turns: [.init(id: "1", start: 0, end: 0.6), .init(id: "1", start: 1.8, end: 3)],
      rightTime: 1.65)
    XCTAssertEqual(output.words.map(\.assignedSpeaker), Array(repeating: "1", count: 4))
  }
}
