import XCTest

@testable import DictCore

final class VoiceProfileMatcherTests: XCTestCase {
  typealias Matcher = VoiceProfileMatcher

  private func at(_ degrees: Double) -> [Float] {
    let radians = degrees * Double.pi / 180
    return [Float(cos(radians)), Float(sin(radians)), 0, 0]
  }

  private func matcher(
    threshold: Double = 0.55, margin: Double = 0.05, share: Double = 0.6
  ) throws -> Matcher {
    var settings = Matcher.Settings()
    settings.threshold = threshold
    settings.margin = margin
    settings.leaderShare = share
    return try Matcher(
      profiles: [.init(label: "A", vectors: [at(0)]), .init(label: "B", vectors: [at(90)])],
      settings: settings)
  }

  func testMatchNeedsTheThresholdAndTheMargin() throws {
    let strict = try matcher(threshold: 0.8, margin: 0.3)
    XCTAssertEqual(strict.decide(at(10)).verdict, .match)
    XCTAssertEqual(strict.decide(at(10)).candidate, "A")
    XCTAssertEqual(strict.decide(at(45)).verdict, .unknown)
    let close = try matcher(threshold: 0.5, margin: 0.3).decide(at(40))
    XCTAssertEqual(close.candidate, "A")
    XCTAssertEqual(close.verdict, .unknown)
    XCTAssertEqual(
      try XCTUnwrap(close.margin), cos(40 * Double.pi / 180) - cos(50 * Double.pi / 180),
      accuracy: 1e-6)
  }

  func testUnknownKeepsTheBestCandidateAndTheNumbers() throws {
    let decision = try matcher(threshold: 0.9).decide(at(30))
    XCTAssertEqual(decision.verdict, .unknown)
    XCTAssertEqual(decision.candidate, "A")
    XCTAssertEqual(decision.similarity, cos(30 * Double.pi / 180), accuracy: 1e-6)
  }

  func testPersonScoreIsTheBestOfTheirVectors() throws {
    let matcher = try Matcher(
      profiles: [
        .init(label: "A", vectors: [at(0), at(80)]), .init(label: "B", vectors: [at(180)]),
      ])
    XCTAssertEqual(matcher.decide(at(85)).candidate, "A")
    XCTAssertEqual(matcher.decide(at(85)).similarity, cos(5 * Double.pi / 180), accuracy: 1e-6)
  }

  func testOneProfileHasNoMargin() throws {
    let matcher = try Matcher(profiles: [.init(label: "A", vectors: [at(0)])])
    let decision = matcher.decide(at(20))
    XCTAssertNil(decision.margin)
    XCTAssertEqual(decision.verdict, .match)
  }

  func testNoVectorOrBadVectorIsUnknownWithoutCandidate() throws {
    let subject = try matcher()
    for vector in [nil, [0, 0, 0, 0], [1, 2], [Float.nan, 0, 0, 0]] as [[Float]?] {
      let decision = subject.decide(vector)
      XCTAssertEqual(decision.verdict, .unknown)
      XCTAssertNil(decision.candidate)
    }
  }

  func testSetupRefusesBadProfiles() {
    XCTAssertThrowsError(try Matcher(profiles: [])) {
      XCTAssertEqual($0 as? Matcher.SetupError, .noProfiles)
    }
    XCTAssertThrowsError(try Matcher(profiles: [.init(label: "A", vectors: [])])) {
      XCTAssertEqual($0 as? Matcher.SetupError, .noProfiles)
    }
    XCTAssertThrowsError(
      try Matcher(profiles: [
        .init(label: "A", vectors: [at(0)]), .init(label: "A", vectors: [at(9)]),
      ])
    ) { XCTAssertEqual($0 as? Matcher.SetupError, .duplicateLabel) }
    XCTAssertThrowsError(try Matcher(profiles: [.init(label: "A", vectors: [[0, 0, 0, 0]])])) {
      XCTAssertEqual($0 as? Matcher.SetupError, .invalidVector)
    }
    XCTAssertThrowsError(try Matcher(profiles: [.init(label: "A", vectors: [at(0), [1, 0]])])) {
      XCTAssertEqual($0 as? Matcher.SetupError, .dimensionMismatch)
    }
  }

  func testDescriptionHidesTheVectors() {
    let text = "\(Matcher.Profile(label: "Secret", vectors: [at(0)]))"
    XCTAssertFalse(text.contains("Secret"))
    XCTAssertFalse(text.contains("1.0"))
  }

  private func turn(_ id: Int, _ speaker: String, _ seconds: Double, _ vector: [Float]?)
    -> Matcher.Turn
  {
    .init(id: id, speaker: speaker, seconds: seconds, vector: vector)
  }

  func testSpeakerTakesTheLeaderWithSixtyPercentOfTheWeight() throws {
    let outcome = try matcher().match(turns: [
      turn(0, "s", 6, at(5)), turn(1, "s", 2, at(85)), turn(2, "s", 2, at(10)),
    ])
    let speaker = try XCTUnwrap(outcome.speakers.first)
    XCTAssertEqual(speaker.decision.verdict, .match)
    XCTAssertEqual(speaker.decision.candidate, "A")
    let expected = (6 * cos(5 * Double.pi / 180) + 2 * cos(10 * Double.pi / 180)) / 8
    XCTAssertEqual(speaker.decision.similarity, expected, accuracy: 1e-6)
  }

  func testSpeakerStaysUnknownWhenTheLeaderIsBelowSixtyPercent() throws {
    let outcome = try matcher().match(turns: [turn(0, "s", 4, at(5)), turn(1, "s", 3.9, at(85))])
    let speaker = try XCTUnwrap(outcome.speakers.first)
    XCTAssertEqual(speaker.decision.verdict, .unknown)
    XCTAssertEqual(speaker.decision.candidate, "A", "the heavier person is still named")
  }

  func testDoubtfulRepliesDiluteTheLeader() throws {
    let outcome = try matcher().match(turns: [turn(0, "s", 4, at(5)), turn(1, "s", 6, at(45))])
    XCTAssertEqual(try XCTUnwrap(outcome.speakers.first).decision.verdict, .unknown)
  }

  func testConfidentReplyOverridesTheSpeaker() throws {
    let outcome = try matcher().match(turns: [
      turn(0, "s", 9, at(5)), turn(1, "s", 2, at(85)), turn(2, "s", 3, at(45)),
    ])
    XCTAssertEqual(try XCTUnwrap(outcome.speakers.first).decision.candidate, "A")
    let replies = outcome.replies
    XCTAssertEqual(replies[0].candidate, "A")
    XCTAssertFalse(replies[0].overridesSpeaker)
    XCTAssertEqual(replies[1].candidate, "B")
    XCTAssertTrue(replies[1].overridesSpeaker)
    XCTAssertEqual(replies[2].candidate, "A", "a doubtful reply keeps the speaker's person")
    XCTAssertFalse(replies[2].overridesSpeaker)
  }

  func testMergedSlotDoesNotGiveTheLeaderNameToAnotherVoice() throws {
    let one = try Matcher(profiles: [.init(label: "A", vectors: [at(0)])])
    let outcome = one.match(turns: [
      turn(0, "s", 8, at(5)), turn(1, "s", 3, at(78)), turn(2, "s", 3, at(84)),
    ])
    XCTAssertEqual(try XCTUnwrap(outcome.speakers.first).decision.candidate, "A")
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", nil, nil])
    XCTAssertEqual(outcome.replies.map(\.overridesSpeaker), [false, true, true])
  }

  func testLeaderTakesAReplyJustBelowTheThresholdButNotFarBelow() throws {
    let two = try Matcher(profiles: [
      .init(label: "A", vectors: [at(0)]), .init(label: "B", vectors: [at(180)]),
    ])
    let outcome = two.match(turns: [
      turn(0, "s", 8, at(5)), turn(1, "s", 3, at(55)), turn(2, "s", 3, at(65)),
    ])
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", "A", nil])
  }

  func testOneProfileUsesTheThresholdWithoutTolerance() throws {
    let one = try Matcher(profiles: [.init(label: "A", vectors: [at(0)])])
    let outcome = one.match(turns: [turn(0, "s", 8, at(5)), turn(1, "s", 3, at(55))])
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", nil])
  }

  func testAnotherConfidentPersonBeatsTheLeader() throws {
    let outcome = try matcher().match(turns: [turn(0, "s", 9, at(5)), turn(1, "s", 3, at(85))])
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", "B"])
  }

  func testReplyAmbiguousBetweenTheLeaderAndAnotherGoesToTheLeader() throws {
    let subject = try matcher(threshold: 0.6, margin: 0.1)
    let outcome = subject.match(turns: [turn(0, "s", 9, at(5)), turn(1, "s", 3, at(47))])
    XCTAssertEqual(outcome.replies[1].own.verdict, .unknown)
    XCTAssertEqual(outcome.replies[1].candidate, "A")
  }

  func testReplyOfAnUnknownSpeakerCanStillMatch() throws {
    let outcome = try matcher().match(turns: [turn(0, "s", 4, at(5)), turn(1, "s", 3.9, at(85))])
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", "B"])
    XCTAssertEqual(outcome.replies.map(\.overridesSpeaker), [true, true])
  }

  func testShortReplyIsNotComparedAndStaysUnknown() throws {
    let outcome = try matcher().match(turns: [
      turn(0, "s", 5, at(5)), turn(1, "s", 0.9, at(85)), turn(2, "s", 0.5, at(5)),
      turn(3, "s", 0.4, nil),
    ])
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", nil, nil, nil])
    XCTAssertNil(outcome.replies[1].own.candidate)
    XCTAssertEqual(outcome.replies.map(\.overridesSpeaker), [false, true, true, true])
  }

  func testSpeakersAreDecidedApartAndSorted() throws {
    let outcome = try matcher().match(turns: [turn(0, "z", 3, at(85)), turn(1, "a", 3, at(5))])
    XCTAssertEqual(outcome.speakers.map(\.speaker), ["a", "z"])
    XCTAssertEqual(outcome.speakers.map(\.decision.candidate), ["A", "B"])
  }

  func testMatchingNeverChangesTheSegments() throws {
    let segments = [
      TranscriptSegment(start: 0, end: 4.25, text: "первая реплика", speakerID: "1"),
      TranscriptSegment(start: 4.5, end: 5.0, text: "ok", speakerID: "2"),
      TranscriptSegment(start: 5.5, end: 9.5, text: "third", speakerID: nil),
      TranscriptSegment(
        start: 10, end: 14, text: "me", speakerID: OwnVoice.speakerID, channel: OwnVoice.channel),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let before = try encoder.encode(segments)
    var asked: [Double] = []
    let outcome = try SpeakerProfileMatching.match(segments: segments, matcher: matcher()) {
      asked.append($0.start)
      return self.at(5)
    }
    XCTAssertEqual(try encoder.encode(segments), before)
    XCTAssertEqual(asked, [0], "short, unlabeled and own-voice segments are not embedded")
    XCTAssertEqual(outcome.replies.map(\.id), [0, 1])
    XCTAssertEqual(outcome.replies.map(\.candidate), ["A", nil])
  }

  func testTurnsKeepShortRepliesAndSkipTheOwnTrackWithOrWithoutChannel() throws {
    let segments = [
      TranscriptSegment(start: 0, end: 0.4, text: "", speakerID: "9"),
      TranscriptSegment(start: 1, end: 6, text: "", speakerID: OwnVoice.speakerID),
      TranscriptSegment(
        start: 7, end: 12, text: "", speakerID: OwnVoice.speakerID, channel: OwnVoice.channel),
      TranscriptSegment(start: 13, end: 17, text: "", speakerID: "1"),
    ]
    let turns = SpeakerProfileMatching.turns(segments: segments, minimumSeconds: 1) { _ in at(5) }
    XCTAssertEqual(turns.map(\.id), [0, 3])
    XCTAssertNil(turns[0].vector, "a slot of one short reply is still a turn, without a vector")
    XCTAssertNotNil(turns[1].vector)
    let outcome = try matcher().match(turns: turns)
    XCTAssertEqual(outcome.speakers.map(\.speaker), ["1", "9"])
  }

  func testProfileFilesRoundTripAndRefuseAnotherModel() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    XCTAssertThrowsError(try VoiceProfileFiles.load(directory: folder, modelID: "m")) {
      XCTAssertEqual($0 as? VoiceProfileFiles.LoadError, .noProfiles)
    }
    try VoiceProfileFiles.write(.init(label: "A", vectors: [at(0)]), modelID: "m", to: folder)
    try VoiceProfileFiles.write(
      .init(label: "B", vectors: [at(90), at(80)]), modelID: "m", to: folder)
    let loaded = try VoiceProfileFiles.load(directory: folder, modelID: "m")
    XCTAssertEqual(loaded.map(\.label), ["A", "B"])
    XCTAssertEqual(loaded[1].vectors.count, 2)
    XCTAssertThrowsError(try VoiceProfileFiles.load(directory: folder, modelID: "other")) {
      XCTAssertEqual($0 as? VoiceProfileFiles.LoadError, .modelMismatch)
    }
    try Data("{}".utf8).write(to: folder.appendingPathComponent("C.json"))
    XCTAssertThrowsError(try VoiceProfileFiles.load(directory: folder, modelID: "m")) {
      XCTAssertEqual($0 as? VoiceProfileFiles.LoadError, .unreadableFile)
    }
  }

  private struct ParityFile: Decodable {
    struct Decision: Decodable {
      let candidate: String?
      let similarity: Double
      let margin: Double?
      let verdict: String
    }
    struct Turn: Decodable {
      let id: Int
      let speaker: String
      let seconds: Double
      let vector: [Float]?
    }
    struct Reply: Decodable {
      let id: Int
      let own: Decision
      let candidate: String?
      let overridesSpeaker: Bool
    }
    struct Speaker: Decodable {
      let speaker: String
      let candidate: String?
      let similarity: Double
      let margin: Double?
      let verdict: String
    }
    struct Expected: Decodable {
      let speakers: [Speaker]
      let replies: [Reply]
    }
    struct Settings: Decodable {
      let threshold: Double
      let margin: Double
      let minimumTurnSeconds: Double
      let leaderShare: Double
      let leaderTolerance: Double
      private enum CodingKeys: String, CodingKey {
        case threshold, margin
        case minimumTurnSeconds = "minimum_turn_seconds"
        case leaderShare = "leader_share"
        case leaderTolerance = "leader_tolerance"
      }
    }
    struct Case: Decodable {
      let name: String
      let settings: Settings
      let profiles: [String: [[Float]]]
      let turns: [Turn]
      let expected: Expected
    }
    let cases: [Case]
  }

  func testPythonParityFixture() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let url = root.appendingPathComponent("scripts/tests/fixtures/voice_match_parity.json")
    let file = try JSONDecoder().decode(ParityFile.self, from: Data(contentsOf: url))
    XCTAssertGreaterThan(file.cases.count, 50)
    var matches = 0
    var overrides = 0
    for item in file.cases {
      var settings = Matcher.Settings()
      settings.threshold = item.settings.threshold
      settings.margin = item.settings.margin
      settings.minimumTurnSeconds = item.settings.minimumTurnSeconds
      settings.leaderShare = item.settings.leaderShare
      settings.leaderTolerance = item.settings.leaderTolerance
      let profiles = item.profiles.map { Matcher.Profile(label: $0.key, vectors: $0.value) }
      let matcher = try Matcher(profiles: profiles, settings: settings)
      let outcome = matcher.match(
        turns: item.turns.map {
          .init(id: $0.id, speaker: $0.speaker, seconds: $0.seconds, vector: $0.vector)
        })
      XCTAssertEqual(outcome.speakers.count, item.expected.speakers.count, item.name)
      for (got, want) in zip(outcome.speakers, item.expected.speakers) {
        XCTAssertEqual(got.speaker, want.speaker, item.name)
        compare(got.decision, want.candidate, want.similarity, want.margin, want.verdict, item.name)
        if got.decision.verdict == .match { matches += 1 }
      }
      XCTAssertEqual(outcome.replies.count, item.expected.replies.count, item.name)
      for (got, want) in zip(outcome.replies, item.expected.replies) {
        XCTAssertEqual(got.id, want.id, item.name)
        XCTAssertEqual(got.candidate, want.candidate, item.name)
        XCTAssertEqual(got.overridesSpeaker, want.overridesSpeaker, item.name)
        compare(
          got.own, want.own.candidate, want.own.similarity, want.own.margin, want.own.verdict,
          item.name)
        if got.overridesSpeaker { overrides += 1 }
      }
    }
    XCTAssertGreaterThan(matches, 20)
    XCTAssertGreaterThan(overrides, 20)
  }

  private func compare(
    _ decision: Matcher.Decision, _ candidate: String?, _ similarity: Double, _ margin: Double?,
    _ verdict: String, _ name: String
  ) {
    XCTAssertEqual(decision.candidate, candidate, name)
    XCTAssertEqual(decision.similarity, similarity, accuracy: 1e-6, name)
    XCTAssertEqual(decision.margin == nil, margin == nil, name)
    if let got = decision.margin, let want = margin {
      XCTAssertEqual(got, want, accuracy: 1e-6, name)
    }
    XCTAssertEqual(decision.verdict.rawValue, verdict, name)
  }
}

final class SpeakerProfileMatchingReplyTests: XCTestCase {
  func testEverySlotIsAReplyOnAnyChannelExceptMeAndTheProvisionalLabel() {
    XCTAssertTrue(SpeakerProfileMatching.isReply(speakerID: "mic-1"))
    XCTAssertTrue(SpeakerProfileMatching.isReply(speakerID: "1"))
    XCTAssertTrue(SpeakerProfileMatching.isReply(speakerID: "S2"))
    XCTAssertFalse(SpeakerProfileMatching.isReply(speakerID: OwnVoice.speakerID))
    XCTAssertFalse(SpeakerProfileMatching.isReply(speakerID: OwnVoice.provisionalID))
    XCTAssertFalse(SpeakerProfileMatching.isReply(speakerID: nil))
  }

  func testTurnsCoverMicrophoneSlotsAndSkipMe() {
    let segments = [
      TranscriptSegment(start: 0, end: 3, text: "a", speakerID: "mic-1", channel: "microphone"),
      TranscriptSegment(start: 3, end: 6, text: "b", speakerID: "me", channel: "microphone"),
      TranscriptSegment(start: 6, end: 9, text: "c", speakerID: "2", channel: "system"),
    ]
    let turns = SpeakerProfileMatching.turns(segments: segments, minimumSeconds: 1) { _ in nil }
    XCTAssertEqual(turns.map(\.speaker), ["mic-1", "2"])
  }
}
