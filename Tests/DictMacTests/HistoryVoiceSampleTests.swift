import DictCore
import DictStorage
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@MainActor
final class HistoryVoiceSampleTests: IsolatedTestCase {
  private typealias Fixtures = HistoryVoiceFixtures
  private let rate = 16_000

  private func segment(_ start: Double, _ end: Double, _ speaker: String?, channel: String? = nil)
    -> TranscriptSegment
  {
    TranscriptSegment(start: start, end: end, text: "x", speakerID: speaker, channel: channel)
  }

  func testTheOwnVoiceSlotUsesTheMicrophoneTrackAndEverySlotElseTheMainAudio() {
    let system = URL(fileURLWithPath: "/a/system.m4a")
    let microphone = URL(fileURLWithPath: "/a/mic.m4a")
    let both = HistoryVoiceSample.Audio(system: system, microphone: microphone)
    XCTAssertEqual(HistoryVoiceSample.track(of: "me", in: both), microphone)
    XCTAssertEqual(HistoryVoiceSample.track(of: "S1", in: both), system)
    XCTAssertNil(HistoryVoiceSample.track(of: "me", in: .init(system: system, microphone: nil)))
    XCTAssertNil(HistoryVoiceSample.track(of: "S1", in: .init(system: nil, microphone: microphone)))
  }

  func testTheMicrophoneIsKnownByTheChannelOfTheSegmentsNotByTheSlotName() {
    let main = URL(fileURLWithPath: "/a/main.m4a")
    let microphone = URL(fileURLWithPath: "/a/mic.m4a")
    let dictation = [segment(0, 8, "1", channel: "microphone")]
    XCTAssertEqual(
      HistoryVoiceSample.track(
        of: "1", segments: dictation, in: .init(system: main, microphone: nil, isDictation: true)),
      main)
    let meeting = [
      segment(0, 8, "1", channel: "microphone"), segment(0, 8, "S1", channel: "system"),
    ]
    XCTAssertNil(
      HistoryVoiceSample.track(of: "1", segments: meeting, in: .init(system: main, microphone: nil))
    )
    XCTAssertNil(
      HistoryVoiceSample.track(
        of: "1", segments: dictation, in: .init(system: main, microphone: nil)))
    XCTAssertEqual(
      HistoryVoiceSample.track(
        of: "1", segments: meeting, in: .init(system: main, microphone: microphone)), microphone)
    let odd = [segment(0, 8, "mic-1", channel: "system")]
    XCTAssertEqual(
      HistoryVoiceSample.track(
        of: "mic-1", segments: odd, in: .init(system: main, microphone: microphone)), main)
  }

  func testAMicrophoneSlotUsesTheMicrophoneTrack() {
    let system = URL(fileURLWithPath: "/a/system.m4a")
    let microphone = URL(fileURLWithPath: "/a/mic.m4a")
    let both = HistoryVoiceSample.Audio(system: system, microphone: microphone)
    XCTAssertEqual(HistoryVoiceSample.track(of: "mic-2", in: both), microphone)
    XCTAssertNil(HistoryVoiceSample.track(of: "mic-2", in: .init(system: system, microphone: nil)))
  }

  func testAMicrophoneSlotLosesTheSystemSpeechAndTheOtherMicrophoneSlots() {
    let margin = EchoFilter.window
    let segments = [
      segment(0, 20, "mic-1", channel: "microphone"), segment(8, 10, "S1"),
      segment(15, 18, "mic-2", channel: "microphone"),
    ]
    let replies = HistoryVoiceSample.replies(of: "mic-1", in: segments)
    let side = HistoryVoiceSample.otherSlotMargin
    XCTAssertEqual(replies.map(\.start), [0, 10 + margin, 18 + side])
    XCTAssertEqual(replies.map(\.end), [8 - margin, 15 - side, 20])
    let own = [
      segment(0, 10, "me", channel: "microphone"), segment(4, 6, "mic-1", channel: "microphone"),
    ]
    XCTAssertEqual(HistoryVoiceSample.replies(of: "me", in: own).map(\.end), [4 - side, 10])
  }

  func testRepliesAreOnlyTheOnesOfTheSlotInOrderAndOverlapsAreJoined() {
    let segments = [
      segment(10, 12, "S1"), segment(0, 3, "S1"), segment(1, 5, "S1"), segment(5, 8, "S2"),
      segment(20, 20, "S1"), segment(30, 32, nil),
    ]
    let replies = HistoryVoiceSample.replies(of: "S1", in: segments)
    XCTAssertEqual(replies.map(\.start), [0, 10])
    XCTAssertEqual(replies.map(\.end), [5 - HistoryVoiceSample.otherSlotMargin, 12])
  }

  func testTheOwnVoiceSlotTakesTheMicrophoneUtterancesAndAnyOtherSlotTakesItsOwnOnAnyChannel() {
    let segments = [
      segment(0, 2, "me", channel: "microphone"), segment(3, 5, "S1"),
      segment(6, 8, "S1", channel: "microphone"),
    ]
    XCTAssertEqual(HistoryVoiceSample.replies(of: "me", in: segments).map(\.start), [0])
    XCTAssertEqual(HistoryVoiceSample.replies(of: "S1", in: segments).map(\.start), [3, 6])
  }

  func testTheJoinedAudioFollowsTheRepliesAcrossBlockBorders() throws {
    let all = (0..<(10 * rate)).map { Float($0) }
    let joined = try HistoryVoiceSample.samples(
      in: VoiceSampleSource(samples: all), replies: [(0.5, 1.5), (3, 3.25), (9.5, 12)])
    var expected = Array(all[8_000..<24_000])
    expected += all[48_000..<52_000]
    expected += all[152_000..<160_000]
    XCTAssertEqual(joined, expected)
  }

  func testCollectingStopsOnceThereIsEnoughAudio() throws {
    let all = [Float](repeating: 0.1, count: 400 * rate)
    let joined = try HistoryVoiceSample.samples(
      in: VoiceSampleSource(samples: all), replies: [(0, 400)])
    XCTAssertGreaterThanOrEqual(joined.count, HistoryVoiceSample.collectedSeconds * rate)
    XCTAssertLessThan(joined.count, (HistoryVoiceSample.collectedSeconds + 2) * rate)
  }

  func testRepliesOfTheHistoryAndTheSameSoundAsAFileGiveTheSameSample() async throws {
    let folder = try Fixtures.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = Fixtures.voice(0.1, seconds: 6, phase: 3)
    let other = Fixtures.voice(0.2, seconds: 5, phase: 11)
    let again = Fixtures.voice(0.1, seconds: 7, phase: 17)
    let record = first + other + again
    let margin = Int(HistoryVoiceSample.otherSlotMargin * 16_000)
    let recordURL = folder.appendingPathComponent("record.wav")
    try Fixtures.writeWAV(record, to: recordURL)
    let fileURL = folder.appendingPathComponent("joined.wav")
    try Fixtures.writeWAV(
      Array(first.dropLast(margin)) + Array(again.dropFirst(margin)), to: fileURL)
    let segments = [
      segment(0, 3, "S1"), segment(3, 6, "S1"), segment(6, 11, "S2"), segment(11, 18, "S1"),
    ]

    let history = Saver()
    let historyModel = HistoryVoiceSampleModel(
      saver: history, makeAnalyzer: { Fixtures.analyzer() }, onSaved: {})
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    historyModel.begin(target, isSelf: false)
    await historyModel.add(
      to: anna, target: target,
      segments: segments, audio: .init(system: recordURL, microphone: nil), consented: true)
    XCTAssertEqual(historyModel.phase, .saved(target, note: nil))

    let file = Saver()
    let importModel = VoiceSampleImportModel(
      saver: file, makeAnalyzer: { Fixtures.analyzer() }, onSaved: {})
    importModel.begin(person: UUID(), name: "Anna", isSelf: false)
    importModel.choose([fileURL])
    await importModel.importFiles(consented: true)
    guard case .done(let results) = importModel.phase else {
      return XCTFail("\(importModel.phase)")
    }
    XCTAssertEqual(results.map(\.outcome), [.saved])

    let fromHistory = try XCTUnwrap(history.saved.withLock { $0.first })
    let fromFile = try XCTUnwrap(file.saved.withLock { $0.first })
    XCTAssertEqual(fromHistory.vector, fromFile.vector)
    XCTAssertEqual(fromHistory.source, .historyTurns)
    XCTAssertEqual(fromFile.source, .fileRange)
  }

  func testTheOtherSlotGivesAnotherVectorThanTheFirstOne() async throws {
    let folder = try Fixtures.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let record = Fixtures.voice(0.1, seconds: 10) + Fixtures.voice(0.2, seconds: 10)
    let url = folder.appendingPathComponent("record.wav")
    try Fixtures.writeWAV(record, to: url)
    let segments = [segment(0, 10, "S1"), segment(10, 20, "S2")]
    let saver = Saver()
    let model = HistoryVoiceSampleModel(
      saver: saver, makeAnalyzer: { Fixtures.analyzer() }, onSaved: {})
    for slot in ["S1", "S2"] {
      let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: slot, person: anna.id)
      model.begin(target, isSelf: false)
      await model.add(
        to: anna, target: target,
        segments: segments, audio: .init(system: url, microphone: nil), consented: true)
    }
    let vectors = saver.saved.withLock { $0.map(\.vector) }
    XCTAssertEqual(vectors.count, 2)
    XCTAssertNotEqual(vectors[0], vectors[1])
  }

  private let anna = PersonChoice(id: UUID(), name: "Anna", enabled: true)

  private final class Saver: VoiceSampleSaving, HistorySampleSaving, Sendable {
    struct Saved {
      let person: UUID
      let isSelf: Bool
      let vector: [Float]
      let source: SampleSource
    }
    let saved = Mutex<[Saved]>([])
    func saveHistorySample(
      _ accepted: VoiceEnrollmentGate.Accepted, recording: UUID, slot: String, person: UUID,
      locale: String
    ) throws {
      saved.withLock {
        $0.append(
          Saved(person: person, isSelf: false, vector: accepted.vector, source: .historyTurns))
      }
    }
    func save(
      _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
      source: SampleSource
    ) throws {
      saved.withLock {
        $0.append(Saved(person: person, isSelf: isSelf, vector: accepted.vector, source: source))
      }
    }
  }

  private final class Seen: Sendable {
    private let names = Mutex<[String]>([])
    func add(_ name: String) { names.withLock { $0.append(name) } }
    var all: [String] { names.withLock { $0 } }
  }

  private struct Reader: VoiceSampleFileReading {
    let seen: Seen
    func source(at url: URL) throws -> VoiceSampleSource {
      seen.add(url.lastPathComponent)
      return VoiceSampleSource(samples: [Float](repeating: 0.1, count: 50 * 16_000))
    }
  }

  private func model(saver: Saver = Saver(), reader: Reader? = nil) -> HistoryVoiceSampleModel {
    HistoryVoiceSampleModel(
      saver: saver, reader: reader ?? Reader(seen: Seen()),
      makeAnalyzer: { Fixtures.analyzer() }, onSaved: {})
  }

  private let audio = HistoryVoiceSample.Audio(
    system: URL(fileURLWithPath: "/h/system.m4a"), microphone: URL(fileURLWithPath: "/h/mic.m4a"))
  private let segments = [
    TranscriptSegment(start: 0, end: 20, text: "x", speakerID: "S1"),
    TranscriptSegment(start: 25, end: 45, text: "x", speakerID: "me", channel: "microphone"),
  ]

  func testNothingRunsWithoutConsent() async {
    let saver = Saver()
    let model = model(saver: saver)
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(target, isSelf: false)
    await model.add(
      to: anna, target: target, segments: segments,
      audio: audio, consented: false)
    XCTAssertEqual(model.phase, .confirming(target))
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testNothingRunsWithoutTheStartOfTheAction() async {
    let saver = Saver()
    let model = model(saver: saver)
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    await model.add(
      to: anna, target: target, segments: segments,
      audio: audio, consented: true)
    XCTAssertEqual(model.phase, .idle)
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testWithoutAudioNothingIsReadAndNothingIsSaved() async {
    let saver = Saver()
    let seen = Seen()
    let model = model(saver: saver, reader: Reader(seen: seen))
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(target, isSelf: false)
    await model.add(
      to: anna, target: target, segments: segments,
      audio: .init(system: nil, microphone: audio.microphone), consented: true)
    XCTAssertEqual(model.phase, .confirming(target))
    XCTAssertTrue(seen.all.isEmpty)
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testTheOwnVoiceSlotIsReadFromTheMicrophoneTrackAndKeepsTheSelfFlag() async {
    let saver = Saver()
    let seen = Seen()
    let model = model(saver: saver, reader: Reader(seen: seen))
    let me = UUID()
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "me", person: me)
    model.begin(target, isSelf: true)
    await model.add(
      to: PersonChoice(id: me, name: "Me", enabled: true, isSelf: true), target: target,
      segments: segments, audio: audio, consented: true)
    XCTAssertEqual(model.phase, .saved(target, note: nil))
    XCTAssertEqual(seen.all, ["mic.m4a"])
    let saved = saver.saved.withLock { $0 }
    XCTAssertEqual(saved.map(\.person), [me])
  }

  func testARefusalShowsTheTextOfTheFileUploadAndSavesNothing() async {
    let saver = Saver()
    let model = model(saver: saver)
    let short = [TranscriptSegment(start: 0, end: 2, text: "x", speakerID: "S1")]
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(target, isSelf: false)
    await model.add(
      to: anna, target: target, segments: short,
      audio: audio, consented: true)
    XCTAssertEqual(
      model.phase,
      .refused(target, VoiceSampleImportModel.message(for: .speechBelowHardFloor)))
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testMissingModelsGiveTheModelsMessage() async {
    let model = HistoryVoiceSampleModel(
      saver: Saver(), reader: Reader(seen: Seen()),
      makeAnalyzer: { throw VoiceSampleError.modelsMissing }, onSaved: {})
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(target, isSelf: false)
    await model.add(
      to: anna, target: target, segments: segments,
      audio: audio, consented: true)
    XCTAssertEqual(model.phase, .failed(target, L10n.text("people.error-enroll-models")))
  }

  func testTheSavedSampleReloadsPeopleOnce() async {
    let reloads = Mutex(0)
    let model = HistoryVoiceSampleModel(
      saver: Saver(), reader: Reader(seen: Seen()), makeAnalyzer: { Fixtures.analyzer() },
      onSaved: { reloads.withLock { $0 += 1 } })
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(target, isSelf: false)
    await model.add(
      to: anna, target: target, segments: segments,
      audio: audio, consented: true)
    XCTAssertEqual(reloads.withLock { $0 }, 1)
  }

  func testTheTimeOfAnotherSlotOnTheSameTrackIsCutOut() {
    let segments = [segment(0, 12, "S1"), segment(2, 10, "S2")]
    let replies = HistoryVoiceSample.replies(of: "S1", in: segments)
    let side = HistoryVoiceSample.otherSlotMargin
    XCTAssertEqual(replies.map(\.start), [0, 10 + side])
    XCTAssertEqual(replies.map(\.end), [2 - side, 12])
    XCTAssertTrue(
      HistoryVoiceSample.replies(of: "S2", in: segments).isEmpty, "Both voices sound there")
  }

  func testAnUnlabeledSystemSegmentIsCutOutButTheMicrophoneIsNotForASystemSlot() {
    let segments = [
      segment(0, 10, "S1"), segment(4, 5, nil), segment(7, 9, "me", channel: "microphone"),
    ]
    let replies = HistoryVoiceSample.replies(of: "S1", in: segments)
    let side = HistoryVoiceSample.otherSlotMargin
    XCTAssertEqual(replies.map(\.start), [0, 5 + side])
    XCTAssertEqual(replies.map(\.end), [4 - side, 10])
  }

  func testTheOwnVoiceLosesTheSystemSpeechWithTheEchoMargin() {
    let margin = EchoFilter.window
    let segments = [
      segment(0, 20, "me", channel: "microphone"), segment(8, 10, "S1"),
    ]
    let replies = HistoryVoiceSample.replies(of: "me", in: segments)
    XCTAssertEqual(replies.map(\.start), [0, 10 + margin])
    XCTAssertEqual(replies.map(\.end), [8 - margin, 20])
  }

  func testTheJoinedSampleHasNoAudioFromTheRangeOfAnotherSlot() throws {
    let all = (0..<(14 * rate)).map { Float($0) }
    let segments = [segment(0, 12, "S1"), segment(2, 10, "S2")]
    let joined = try HistoryVoiceSample.samples(
      in: VoiceSampleSource(samples: all),
      replies: HistoryVoiceSample.replies(of: "S1", in: segments))
    XCTAssertEqual(
      joined, Array(all[0..<(3 * rate / 2)]) + Array(all[(21 * rate / 2)..<(12 * rate)]))
  }

  func testTheSampleHasNoAudioOfAVoiceThatSpeaksOverTheSlotAfterTheFinalAlignment() throws {
    let tokens = (0..<40).map { RecognizedToken(time: Double($0) * 0.5, piece: " w\($0)") }
    let turns = [
      SpeakerTurn(id: "1", start: 0, end: 20), SpeakerTurn(id: "2", start: 9, end: 11),
    ]
    var settings = OfflineTranscriptAligner.Settings()
    settings.renumberSpeakers = false
    let aligned = OfflineTranscriptAligner(settings: settings)
      .detailedAlignment(tokens: tokens, turns: turns, duration: 20).segments
    var audio = Fixtures.voice(0.1, seconds: 20)
    let heard = Fixtures.voice(0.2, seconds: 2.8)
    for (index, value) in heard.enumerated() { audio[Int(8.6 * 16_000) + index] += value }
    XCTAssertTrue(
      aligned.contains { $0.speakerID == "1" }, "The slot has replies: \(aligned.map(\.speakerID))")
    let joined = try HistoryVoiceSample.samples(
      in: VoiceSampleSource(samples: audio),
      replies: HistoryVoiceSample.replies(of: "1", in: aligned))
    XCTAssertFalse(joined.isEmpty)
    XCTAssertLessThan(try XCTUnwrap(joined.max()), 0.2, "The second voice is in the sample")
  }

  func testASampleWithAnotherVoiceOverTheSlotIsRefusedByTheGate() async throws {
    let folder = try Fixtures.temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    var audio = Fixtures.voice(0.1, seconds: 20)
    for (index, value) in Fixtures.voice(0.2, seconds: 6).enumerated() {
      audio[8 * 16_000 + index] += value
    }
    let url = folder.appendingPathComponent("record.wav")
    try Fixtures.writeWAV(audio, to: url)
    let saver = Saver()
    let model = HistoryVoiceSampleModel(
      saver: saver, makeAnalyzer: { Fixtures.analyzer() }, onSaved: {})
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(target, isSelf: false)
    await model.add(
      to: anna, target: target, segments: [segment(0, 20, "S1")],
      audio: .init(system: url, microphone: nil), consented: true)
    guard case .refused = model.phase else { return XCTFail("\(model.phase)") }
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  private let boris = PersonChoice(id: UUID(), name: "Boris", enabled: true)

  func testTheOwnProfileIsRefusedAtOnceForASystemSlotAndNothingIsRead() async {
    let saver = Saver()
    let seen = Seen()
    let model = model(saver: saver, reader: Reader(seen: seen))
    let me = PersonChoice(id: UUID(), name: "Me", enabled: true, isSelf: true)
    let target = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: me.id)
    model.begin(target, isSelf: true)
    XCTAssertEqual(model.phase, .refused(target, L10n.text("speaker-link.sample-self-mic")))
    await model.add(
      to: me, target: target, segments: segments, audio: audio, consented: true)
    XCTAssertTrue(seen.all.isEmpty)
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testTheConsentForOnePersonDoesNotSaveASampleForAnother() async {
    let saver = Saver()
    let model = model(saver: saver)
    let forAnna = HistoryVoiceSampleModel.Target(recording: UUID(), slot: "S1", person: anna.id)
    model.begin(forAnna, isSelf: false)
    await model.add(
      to: boris, target: forAnna, segments: segments, audio: audio, consented: true)
    XCTAssertEqual(model.phase, .confirming(forAnna))
    let forBoris = HistoryVoiceSampleModel.Target(
      recording: forAnna.recording, slot: "S1", person: boris.id)
    await model.add(
      to: boris, target: forBoris, segments: segments, audio: audio, consented: true)
    XCTAssertEqual(model.phase, .confirming(forAnna))
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }
}
