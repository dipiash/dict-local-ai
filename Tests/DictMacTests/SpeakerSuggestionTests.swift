import DictApplication
import DictCore
import Foundation
import XCTest

@testable import DictLocalAI
@testable import DictStorage

@MainActor
final class SpeakerSuggestionTests: IsolatedTestCase {
  private struct Setup {
    let folder: URL
    let history: RecordingStore
    let service: PeopleService
    let model: SpeakerLinksModel
    let seed: VoiceDataCoordinator
  }

  private func setup() throws -> Setup {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-suggestions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let keys = InMemoryVoiceKeyProvider()
    let service = PeopleService.make(folder, history, keys)
    let seed = VoiceDataCoordinator(
      directory: PeopleDirectory.url(dataDirectory: folder), history: history, keyProvider: keys,
      sealer: AESGCMVoiceSampleSealer())
    return Setup(
      folder: folder, history: history, service: service,
      model: SpeakerLinksModel(service: service), seed: seed)
  }

  private func model(_ id: String) -> EmbeddingModelRecord {
    EmbeddingModelRecord(
      modelID: id, family: "test", revision: "r1",
      weightsSHA256: String(repeating: "a", count: 64), dimension: 4, frontendHash: "fh",
      runtime: "test")
  }

  private func person(_ s: Setup, _ name: String, sampleOf modelID: String) throws -> PersonRecord {
    let people = try s.seed.people()
    try people.registerModel(model(modelID))
    let created = try people.createPerson(name: name)
    try people.addSample(
      person: created.id, modelID: modelID, vector: [1, 0, 0, 0], netSpeechSeconds: 12,
      source: .fileRange,
      consent: ConsentStatement(
        statementVersion: "1", locale: "en", subject: .otherAttested, scope: "test"))
    return try XCTUnwrap(try people.person(id: created.id))
  }

  private func record(_ history: RecordingStore) throws -> (id: UUID, layout: String) {
    var document = FileTranscript(source: "Meeting", duration: 4)
    document.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Hello there", speakerID: "1"),
      TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
    ]
    let id = try history.create(document, category: .meeting)
    return (id, try XCTUnwrap(try history.layoutHash(for: id)))
  }

  @discardableResult
  private func suggest(
    _ s: Setup, _ recording: UUID, slot: String = "1", person: PersonRecord
  ) throws -> MatchingRun {
    let run = try s.history.beginMatchingRun(
      recording: recording, slot: slot, modelID: VoiceProfileModel.id)
    try s.history.commitAutoResult(
      run, person: person.id, mode: .suggested, personEligible: { true })
    return run
  }

  private func rows(_ s: Setup, _ id: UUID) throws -> [String] {
    try s.history.assignments(for: id).map { "\($0.speakerSlot):\($0.kind.rawValue)" }.sorted()
  }

  private func choice(
    _ name: String, enabled: Bool = true, sample: Bool = true
  ) -> PersonChoice {
    PersonChoice(id: UUID(), name: name, enabled: enabled, hasCurrentSample: sample)
  }

  private func links(_ person: PersonChoice, runID: String? = "run-1") -> SpeakerSlotLink? {
    let row = SpeakerAssignment(
      recordingID: UUID(), speakerSlot: "1", personID: person.id, kind: .auto, mode: .suggested,
      modelID: nil, runID: runID, layoutHash: "h", stale: false)
    return SpeakerLinkResolver.links(
      SpeakerLinkSnapshot(
        recording: UUID(), layoutHash: "h", assignments: [row], people: [person]))["1"]
  }

  func testASuggestionIsShownOnlyForAnEnabledProfileWithASampleOfTheCurrentModel() {
    let usable = choice("Anna")
    XCTAssertEqual(links(usable)?.suggested, usable)
    XCTAssertEqual(links(usable)?.suggestedRunID, "run-1")
    XCTAssertNil(links(choice("Off", enabled: false))?.suggested)
    XCTAssertNil(links(choice("NoSample", sample: false))?.suggested)
    XCTAssertNil(links(usable, runID: nil)?.suggested, "Without its run it cannot be answered")
  }

  func testTheSnapshotMarksAProfileWithoutASampleOfTheCurrentModel() throws {
    let s = try setup()
    let anna = try person(s, "Anna", sampleOf: VoiceProfileModel.id)
    let boris = try person(s, "Boris", sampleOf: "another-model")
    let one = try record(s.history)
    let snapshot = try XCTUnwrap(try s.service.snapshot(recording: one.id))
    XCTAssertEqual(snapshot.people.first { $0.id == anna.id }?.hasCurrentSample, true)
    XCTAssertEqual(snapshot.people.first { $0.id == boris.id }?.hasCurrentSample, false)
  }

  func testAnOlderHistoryThatPointsToAProfileWithoutASampleShowsNoSuggestion() async throws {
    let s = try setup()
    let boris = try person(s, "Boris", sampleOf: "another-model")
    let one = try record(s.history)
    try suggest(s, one.id, person: boris)
    await s.model.show(recording: one.id)
    XCTAssertNil(s.model.links["1"]?.suggested)
  }

  func testAcceptingTheShownSuggestionMakesItTheManualLink() async throws {
    let s = try setup()
    let anna = try person(s, "Anna", sampleOf: VoiceProfileModel.id)
    let one = try record(s.history)
    let run = try suggest(s, one.id, person: anna)
    await s.model.show(recording: one.id)
    let context = try XCTUnwrap(s.model.shownContext)
    let accepted = await s.model.acceptSuggestion(
      slot: "1", person: anna.id, runID: run.runID, on: context)
    XCTAssertTrue(accepted)
    XCTAssertEqual(try rows(s, one.id), ["1:manual_assign"])
  }

  func testAnAnswerToASuggestionThatWasReplacedMeanwhileIsRefusedAndWritesNothing() async throws {
    let s = try setup()
    let anna = try person(s, "Anna", sampleOf: VoiceProfileModel.id)
    let one = try record(s.history)
    let shown = try suggest(s, one.id, person: anna)
    await s.model.show(recording: one.id)
    let context = try XCTUnwrap(s.model.shownContext)
    try suggest(s, one.id, person: anna)
    let accepted = await s.model.acceptSuggestion(
      slot: "1", person: anna.id, runID: shown.runID, on: context)
    XCTAssertFalse(accepted)
    XCTAssertEqual(s.model.failure, L10n.text("speaker-link.error-changed"))
    let rejected = await s.model.rejectSuggestion(
      slot: "1", person: anna.id, runID: shown.runID, on: context)
    XCTAssertFalse(rejected)
    XCTAssertEqual(try rows(s, one.id), ["1:auto"])
  }

  func testAnAnswerToASuggestionForAProfileWithoutASampleIsRefused() async throws {
    let s = try setup()
    let boris = try person(s, "Boris", sampleOf: "another-model")
    let one = try record(s.history)
    let run = try suggest(s, one.id, person: boris)
    await s.model.show(recording: one.id)
    let context = try XCTUnwrap(s.model.shownContext)
    let accepted = await s.model.acceptSuggestion(
      slot: "1", person: boris.id, runID: run.runID, on: context)
    XCTAssertFalse(accepted)
    XCTAssertEqual(s.model.failure, L10n.text("speaker-link.error-person"))
    let rejected = await s.model.rejectSuggestion(
      slot: "1", person: boris.id, runID: run.runID, on: context)
    XCTAssertFalse(rejected)
    XCTAssertEqual(try rows(s, one.id), ["1:auto"])
  }

  func testRejectingTheShownSuggestionHidesItAndKeepsTheRejection() async throws {
    let s = try setup()
    let anna = try person(s, "Anna", sampleOf: VoiceProfileModel.id)
    let one = try record(s.history)
    let run = try suggest(s, one.id, person: anna)
    await s.model.show(recording: one.id)
    let context = try XCTUnwrap(s.model.shownContext)
    let rejected = await s.model.rejectSuggestion(
      slot: "1", person: anna.id, runID: run.runID, on: context)
    XCTAssertTrue(rejected)
    XCTAssertEqual(try rows(s, one.id), ["1:manual_reject"])
    XCTAssertNil(s.model.links["1"]?.suggested)
  }

  func testAnOpenCardReadsANewSuggestionAndKeepsItsForm() async throws {
    let s = try setup()
    let anna = try person(s, "Anna", sampleOf: VoiceProfileModel.id)
    let one = try record(s.history)
    await s.model.show(recording: one.id)
    XCTAssertNil(s.model.links["1"]?.suggested)
    s.model.beginCreation(slot: "2")
    try suggest(s, one.id, person: anna)
    await s.model.refreshLinks()
    XCTAssertEqual(s.model.links["1"]?.suggested?.name, "Anna")
    XCTAssertEqual(s.model.creatingSlot, "2", "The form the user opened stays open")
  }

  func testARowDrawnForAnotherRecordShowsNoLinksOfTheOneThatIsOpen() async throws {
    let s = try setup()
    let anna = try person(s, "Anna", sampleOf: VoiceProfileModel.id)
    let first = try record(s.history)
    let second = try record(s.history)
    try suggest(s, first.id, person: anna)
    try suggest(s, second.id, person: anna)
    await s.model.show(recording: first.id)
    let firstContext = try XCTUnwrap(s.model.shownContext)
    await s.model.show(recording: second.id)
    let secondContext = try XCTUnwrap(s.model.shownContext)
    XCTAssertEqual(s.model.link(for: "1", on: secondContext).suggested?.name, "Anna")
    XCTAssertNil(
      s.model.link(for: "1", on: firstContext).suggested,
      "The same slot id of the previous card must not borrow the suggestion")
    XCTAssertNil(s.model.link(for: "1", on: nil).suggested)
  }

  func testTheCandidateNameIsInTheLineAndInBothButtonLabelsInEveryLanguage() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for language in ["en", "ru"] {
      let file = root.appendingPathComponent("Resources/App/\(language).lproj/Localizable.strings")
      let values = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: file), format: nil)
      let catalog = try XCTUnwrap(values as? [String: String])
      let texts = SpeakerLinkRow.suggestionTexts(for: "Boris") { key, arguments in
        String(format: catalog[key] ?? key, arguments: arguments)
      }
      XCTAssertTrue(texts.candidate.contains("Boris"), language)
      XCTAssertTrue(texts.accept.contains("Boris"), language)
      XCTAssertTrue(texts.reject.contains("Boris"), language)
    }
  }
}
