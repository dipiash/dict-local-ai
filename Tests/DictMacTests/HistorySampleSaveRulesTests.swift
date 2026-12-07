import DictCore
import DictSpeakerEmbedding
import DictStorage
import Foundation
import XCTest

@testable import DictLocalAI

final class HistorySampleSaveRulesTests: IsolatedTestCase {
  private typealias Fixtures = HistoryVoiceFixtures

  private struct WideEmbedder: SpeakerWindowEmbedding {
    var modelName: String { "fake" }
    func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
      try Fixtures.ContentEmbedder().embeddings(samples: samples, windows: windows).map {
        $0 + [Float](repeating: 0, count: VoiceProfileModel.dimension - $0.count)
      }
    }
  }

  private struct World {
    let folder: URL
    let history: RecordingStore
    let service: PeopleService
    let recording: UUID
    let layout: String
    let accepted: VoiceEnrollmentGate.Accepted
  }

  private func world() throws -> World {
    let folder = try Fixtures.temporaryFolder()
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let service = PeopleService.make(folder, history, InMemoryVoiceKeyProvider())
    var transcript = FileTranscript(source: "test", duration: 40)
    transcript.complete = true
    transcript.segments = [
      TranscriptSegment(start: 0, end: 20, text: "a", speakerID: "S1"),
      TranscriptSegment(
        start: 20, end: 30, text: "b", speakerID: "me", channel: "microphone"),
      TranscriptSegment(
        start: 30, end: 40, text: "c", speakerID: "mic-1", channel: "microphone"),
    ]
    let recording = try history.create(transcript, category: .file)
    let analyzer = VoiceSampleAnalyzer(
      gate: VoiceEnrollmentGate(
        modelID: VoiceProfileModel.id, dimension: VoiceProfileModel.dimension),
      frameModel: Fixtures.AlwaysSpeech(), embedder: WideEmbedder())
    let analysis = try analyzer.analyze(
      source: VoiceSampleSource(samples: Fixtures.voice(0.1, seconds: 30)))
    guard case .accepted(let accepted) = analysis.verdict else {
      throw XCTSkip("The fixture voice was refused: \(analysis.verdict)")
    }
    return World(
      folder: folder, history: history, service: service, recording: recording,
      layout: try XCTUnwrap(try history.layoutHash(for: recording)), accepted: accepted)
  }

  private func link(_ w: World, slot: String, to person: UUID) throws {
    try w.service.assign(
      SpeakerLinkContext(recording: w.recording, layoutHash: w.layout), slot: slot, person: person)
  }

  private func save(_ w: World, slot: String, person: UUID) throws {
    try w.service.saveHistorySample(
      w.accepted, recording: w.recording, slot: slot, person: person, locale: "en")
  }

  private func sampleCount(_ w: World) throws -> Int {
    try w.service.load().reduce(0) { $0 + $1.samples.count }
  }

  func testASampleIsSavedWhenTheSlotIsStillLinkedToThePerson() throws {
    let w = try world()
    try w.service.create(name: "Anna", isSelf: false)
    let anna = try XCTUnwrap(try w.service.load().first).person.id
    try link(w, slot: "S1", to: anna)
    try save(w, slot: "S1", person: anna)
    XCTAssertEqual(try sampleCount(w), 1)
  }

  func testNothingIsSavedWhenTheSlotWasLinkedToSomebodyElseMeanwhile() throws {
    let w = try world()
    try w.service.create(name: "Anna", isSelf: false)
    try w.service.create(name: "Boris", isSelf: false)
    let people = try w.service.load().map(\.person)
    let anna = try XCTUnwrap(people.first { $0.displayName == "Anna" }).id
    let boris = try XCTUnwrap(people.first { $0.displayName == "Boris" }).id
    try link(w, slot: "S1", to: boris)
    XCTAssertThrowsError(try save(w, slot: "S1", person: anna)) {
      XCTAssertEqual($0 as? HistorySampleError, .assignmentChanged)
    }
    XCTAssertEqual(try sampleCount(w), 0)
  }

  func testTheOwnProfileTakesNoSampleFromASystemSlotButTakesOneFromTheMicrophoneSlot() throws {
    let w = try world()
    try w.service.create(name: "Me", isSelf: true)
    let me = try XCTUnwrap(try w.service.load().first).person.id
    try link(w, slot: "S1", to: me)
    XCTAssertThrowsError(try save(w, slot: "S1", person: me)) {
      XCTAssertEqual($0 as? HistorySampleError, .ownVoiceNeedsMicrophone)
    }
    XCTAssertEqual(try sampleCount(w), 0)
    try link(w, slot: "me", to: me)
    try save(w, slot: "me", person: me)
    XCTAssertEqual(try sampleCount(w), 1)
  }

  func testTheOwnProfileTakesASampleFromTheSlotOfADictationByItsChannel() throws {
    let w = try world()
    try w.service.create(name: "Me", isSelf: true)
    let me = try XCTUnwrap(try w.service.load().first).person.id
    var transcript = FileTranscript(source: "Dictation", duration: 8)
    transcript.complete = true
    transcript.segments = [
      TranscriptSegment(start: 0, end: 8, text: "a", speakerID: "1", channel: "microphone")
    ]
    let dictation = try w.history.create(transcript, category: .dictation)
    try w.service.assign(
      SpeakerLinkContext(
        recording: dictation, layoutHash: try XCTUnwrap(try w.history.layoutHash(for: dictation))),
      slot: "1", person: me)
    try w.service.saveHistorySample(
      w.accepted, recording: dictation, slot: "1", person: me, locale: "en")
    XCTAssertEqual(try sampleCount(w), 1)
  }

  func testTheOwnerReferenceHoldsTheOwnerSamplesOnly() throws {
    let w = try world()
    XCTAssertNil(w.service.ownerVoiceReference(), "No people yet")
    try w.service.create(name: "Me", isSelf: true)
    try w.service.create(name: "Anna", isSelf: false)
    let people = try w.service.load().map(\.person)
    let me = try XCTUnwrap(people.first { $0.isSelf }).id
    let anna = try XCTUnwrap(people.first { !$0.isSelf }).id
    XCTAssertNil(w.service.ownerVoiceReference(), "No sample yet")
    try link(w, slot: "S1", to: anna)
    try save(w, slot: "S1", person: anna)
    XCTAssertNil(w.service.ownerVoiceReference(), "A sample of another person is not the owner's")
    try link(w, slot: "me", to: me)
    try save(w, slot: "me", person: me)
    let reference = try XCTUnwrap(w.service.ownerVoiceReference())
    XCTAssertEqual(reference.vectors.count, 1)
    XCTAssertEqual(reference.vectors[0].count, VoiceProfileModel.dimension)
    XCTAssertNoThrow(try reference.matcher())
  }

  func testTheOwnProfileTakesASampleFromAMicrophoneSlotAssignedByHand() throws {
    let w = try world()
    try w.service.create(name: "Me", isSelf: true)
    let me = try XCTUnwrap(try w.service.load().first).person.id
    try link(w, slot: "mic-1", to: me)
    try save(w, slot: "mic-1", person: me)
    XCTAssertEqual(try sampleCount(w), 1)
  }
}
