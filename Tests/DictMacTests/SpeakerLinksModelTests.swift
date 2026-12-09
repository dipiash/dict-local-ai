import DictApplication
import DictCore
import Foundation
import XCTest

@testable import DictLocalAI
@testable import DictStorage

@MainActor
final class SpeakerLinksModelTests: IsolatedTestCase {
  private struct Setup {
    let folder: URL
    let history: RecordingStore
    let service: PeopleService
    let model: SpeakerLinksModel
    var peopleFolder: URL { PeopleDirectory.url(dataDirectory: folder) }
  }

  private func setup() throws -> Setup {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-speaker-links-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let service = PeopleService.make(folder, history, InMemoryVoiceKeyProvider())
    return Setup(
      folder: folder, history: history, service: service,
      model: SpeakerLinksModel(service: service))
  }

  private func record(_ history: RecordingStore, names: [String: String] = [:]) throws -> UUID {
    var document = FileTranscript(source: "Meeting", duration: 4)
    document.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Hello there", speakerID: "1"),
      TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
    ]
    document.speakerNames = names
    return try history.create(document, category: .meeting)
  }

  private func rows(_ history: RecordingStore, _ id: UUID) throws -> [String] {
    try history.assignments(for: id).map { "\($0.speakerSlot):\($0.kind.rawValue)" }.sorted()
  }

  private func person(_ name: String, enabled: Bool = true) -> PersonChoice {
    PersonChoice(id: UUID(), name: name, enabled: enabled)
  }

  private func row(
    _ slot: String, _ person: PersonChoice, _ kind: AssignmentKind, mode: AutoMode? = nil,
    stale: Bool = false
  ) -> SpeakerAssignment {
    SpeakerAssignment(
      recordingID: UUID(), speakerSlot: slot, personID: person.id, kind: kind, mode: mode,
      modelID: nil, runID: kind == .auto ? "run-1" : nil, layoutHash: "h", stale: stale)
  }

  private func names(
    _ rows: [SpeakerAssignment], people: [PersonChoice], typed: [String: String] = [:]
  ) -> [String: String] {
    let snapshot = SpeakerLinkSnapshot(
      recording: UUID(), layoutHash: "h", assignments: rows, people: people)
    return SpeakerLinkResolver.profileNames(
      links: SpeakerLinkResolver.links(snapshot), typed: typed)
  }

  func testAManualLinkBeatsTypedTextAndAnAutomaticLink() {
    let anna = person("Anna")
    let boris = person("Boris")
    let shown = names(
      [row("1", anna, .manualAssign), row("1", boris, .auto, mode: .applied)],
      people: [anna, boris], typed: ["1": "Typed"])
    XCTAssertEqual(shown, ["1": "Anna"])
  }

  func testASuggestionIsAnOfferAndAnAppliedRowIsAName() {
    XCTAssertTrue(SpeakerLinkResolver.showsAutomaticLink(mode: .suggested))
    XCTAssertTrue(SpeakerLinkResolver.showsAutomaticLink(mode: .applied))
    let anna = person("Anna")
    let boris = person("Boris")
    let rows = [row("1", anna, .auto, mode: .applied), row("2", boris, .auto, mode: .suggested)]
    let snapshot = SpeakerLinkSnapshot(
      recording: UUID(), layoutHash: "h", assignments: rows, people: [anna, boris])
    let links = SpeakerLinkResolver.links(snapshot)
    XCTAssertEqual(links["1"]?.applied, anna)
    XCTAssertEqual(links["1"]?.appliedRunID, "run-1")
    XCTAssertNil(links["1"]?.suggested)
    XCTAssertEqual(links["2"]?.suggested, boris)
    XCTAssertNil(links["2"]?.applied)
    XCTAssertEqual(names(rows, people: [anna, boris]), ["1": "Anna"])
  }

  func testAnAppliedNameReachesTheTextAndTheExportButTypedTextAndManualLinksWin() {
    let anna = person("Anna")
    let boris = person("Boris")
    let applied = [row("1", anna, .auto, mode: .applied)]
    var document = FileTranscript(source: "Meeting", duration: 2)
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello", speakerID: "1")]
    let shown = document.showingProfileNames(names(applied, people: [anna]))
    XCTAssertTrue(shown.plainText.contains("Anna: Hello"))
    XCTAssertEqual(document.speakerNames, [:], "the name is never saved into the transcript")
    XCTAssertEqual(names(applied, people: [anna], typed: ["1": "Typed"]), [:])
    let manual = applied + [row("1", boris, .manualAssign)]
    XCTAssertEqual(names(manual, people: [anna, boris]), ["1": "Boris"])
  }

  func testAManualLinkHidesTheSuggestionOfTheSameSlot() {
    let anna = person("Anna")
    let boris = person("Boris")
    let rows = [row("1", anna, .manualAssign), row("1", boris, .auto, mode: .suggested)]
    let snapshot = SpeakerLinkSnapshot(
      recording: UUID(), layoutHash: "h", assignments: rows, people: [anna, boris])
    let link = SpeakerLinkResolver.links(snapshot)["1"]
    XCTAssertEqual(link?.assigned, anna)
    XCTAssertNil(link?.suggested)
  }

  func testASuggestionThatIsStaleOrOfAnUnknownPersonIsNotShown() {
    let anna = person("Anna")
    let stranger = person("Nobody")
    let rows = [
      row("1", anna, .auto, mode: .suggested, stale: true),
      row("2", stranger, .auto, mode: .suggested),
    ]
    let snapshot = SpeakerLinkSnapshot(
      recording: UUID(), layoutHash: "h", assignments: rows, people: [anna])
    let links = SpeakerLinkResolver.links(snapshot)
    XCTAssertNil(links["1"]?.suggested)
    XCTAssertNil(links["2"]?.suggested)
  }

  func testAStaleRowARejectAndAnUnknownPersonNameNobody() {
    let anna = person("Anna")
    let boris = person("Boris")
    let stranger = person("Nobody")
    let rows = [
      row("1", anna, .manualAssign, stale: true), row("2", boris, .manualReject),
      row("2", stranger, .manualAssign),
    ]
    XCTAssertEqual(names(rows, people: [anna, boris]), [:])
    let snapshot = SpeakerLinkSnapshot(
      recording: UUID(), layoutHash: "h", assignments: rows, people: [anna, boris])
    let links = SpeakerLinkResolver.links(snapshot)
    XCTAssertEqual(links["1"]?.needsConfirmation, true)
    XCTAssertEqual(
      links["1"]?.pendingPeople, [PendingPerson(personID: anna.id, person: anna, rejected: false)])
    XCTAssertEqual(links["1"]?.pendingKeys, ["manual_assign:\(rows[0].personID.uuidString)"])
    XCTAssertEqual(links["2"]?.rejected, [boris])
    XCTAssertNil(links["2"]?.assigned)
  }

  func testALinkOfADisabledPersonStillShows() {
    let anna = person("Anna", enabled: false)
    XCTAssertEqual(names([row("1", anna, .manualAssign)], people: [anna]), ["1": "Anna"])
  }

  func testShowingProfileNamesChangesACopyOnly() {
    var document = FileTranscript(source: "Meeting", duration: 1)
    document.speakerNames = ["1": "Typed"]
    let shown = document.showingProfileNames(["1": "Anna", "2": "Boris"])
    XCTAssertEqual(shown.speakerNames, ["1": "Anna", "2": "Boris"])
    XCTAssertEqual(document.speakerNames, ["1": "Typed"])
  }

  private func pending(_ model: SpeakerLinksModel, _ slot: String) throws -> Set<String> {
    try XCTUnwrap(model.links[slot]).pendingKeys
  }

  private func ctx(_ model: SpeakerLinksModel) throws -> SpeakerLinkContext {
    try XCTUnwrap(model.shownContext)
  }

  func testAssignRejectAndResetShowInTheModelAndNeverTouchTheNamesOrSegments() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history, names: ["1": "Typed"])
    let before = try XCTUnwrap(try s.history.load(id))
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first)

    let assigned = await s.model.assign(slot: "1", person: anna.id, on: try ctx(s.model))
    XCTAssertTrue(assigned)
    XCTAssertEqual(s.model.links["1"]?.assigned?.name, "Anna")
    XCTAssertEqual(
      s.model.profileNames(typed: ["1": "Typed"], shownOn: s.model.shownContext), ["1": "Anna"])

    let rejected = await s.model.reject(slot: "1", person: anna.id, on: try ctx(s.model))
    XCTAssertTrue(rejected)
    XCTAssertNil(s.model.links["1"]?.assigned)
    XCTAssertEqual(s.model.links["1"]?.rejected.map(\.name), ["Anna"])
    XCTAssertEqual(s.model.profileNames(typed: ["1": "Typed"], shownOn: s.model.shownContext), [:])

    _ = await s.model.assign(slot: "2", person: anna.id, on: try ctx(s.model))
    let reset = await s.model.reset(slot: "2", on: try ctx(s.model))
    XCTAssertTrue(reset)
    XCTAssertEqual(try rows(s.history, id), ["1:manual_reject"])
    XCTAssertEqual(
      try s.history.load(id), before, "Text, times, slots and typed names are the same")
  }

  func testCreatingAProfileFromALinkStoresTheProfileAndTheLink() async throws {
    let s = try setup()
    let id = try record(s.history)
    await s.model.show(recording: id)
    XCTAssertEqual(s.model.people, [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path))

    let created = await s.model.createAndAssign(name: " Clara ", slot: "2", on: try ctx(s.model))
    XCTAssertTrue(created)
    XCTAssertEqual(s.model.people.map(\.name), ["Clara"])
    XCTAssertEqual(s.model.links["2"]?.assigned?.name, "Clara")
    XCTAssertTrue(FileManager.default.fileExists(atPath: s.peopleFolder.path))
    let refused = await s.model.createAndAssign(name: "  ", slot: "1", on: try ctx(s.model))
    XCTAssertFalse(refused)
    XCTAssertEqual(s.model.failure, "people.error-name-required")
    XCTAssertEqual(try rows(s.history, id), ["2:manual_assign"])
  }

  func testARecordThatIsNotSavedWritesNothingAndCreatesNoFolder() async throws {
    let s = try setup()
    await s.model.show(recording: nil)
    XCTAssertNil(s.model.shownContext, "Nothing is shown for a record that is not saved")
    let foreign = SpeakerLinkContext(recording: UUID(), layoutHash: "h")
    let calls = [
      await s.model.assign(slot: "1", person: UUID(), on: foreign),
      await s.model.reject(slot: "1", person: UUID(), on: foreign),
      await s.model.reset(slot: "1", on: foreign),
      await s.model.createAndAssign(name: "Clara", slot: "1", on: foreign),
      await s.model.confirmStale(slot: "1", expecting: [], names: [:], on: foreign),
    ]
    XCTAssertEqual(calls, [false, false, false, false, false])
    XCTAssertEqual(try s.history.assignmentRows(), 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path))
    await s.model.show(recording: UUID())
    XCTAssertNil(s.model.shownContext, "A record the history does not have shows nothing")
  }

  func testAChangedLayoutRefusesTheActionAndTheRetryUsesTheNewLayout() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first)
    let seen = try ctx(s.model)
    var changed = try XCTUnwrap(try s.history.load(id))
    changed.segments.append(TranscriptSegment(start: 2, end: 3, text: "More", speakerID: "2"))
    try s.history.replace(id, transcript: changed)

    let first = await s.model.assign(slot: "1", person: anna.id, on: seen)
    XCTAssertFalse(first)
    XCTAssertEqual(s.model.failure, "speaker-link.error-changed")
    XCTAssertEqual(try s.history.assignmentRows(), 0)
    let retry = await s.model.assign(slot: "1", person: anna.id, on: try ctx(s.model))
    XCTAssertTrue(retry)
    XCTAssertNil(s.model.failure)
    XCTAssertEqual(s.model.links["1"]?.assigned?.name, "Anna")
  }

  func testAnActionOnAnotherLayoutThanTheShownOneIsRefusedBeforeAnyWrite() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first)
    let other = SpeakerLinkContext(recording: id, layoutHash: "not the shown layout")
    let done = await s.model.assign(slot: "1", person: anna.id, on: other)
    XCTAssertFalse(done)
    XCTAssertEqual(s.model.failure, "speaker-link.error-changed")
    XCTAssertEqual(try s.history.assignmentRows(), 0)
  }

  private func twoStaleSlots(_ s: Setup) async throws -> UUID {
    try s.service.create(name: "Anna", isSelf: false)
    try s.service.create(name: "Boris", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first { $0.name == "Anna" })
    let boris = try XCTUnwrap(s.model.people.first { $0.name == "Boris" })
    _ = await s.model.assign(slot: "1", person: anna.id, on: try ctx(s.model))
    _ = await s.model.assign(slot: "2", person: boris.id, on: try ctx(s.model))
    var changed = try XCTUnwrap(try s.history.load(id))
    changed.segments[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
    try s.history.replace(id, transcript: changed)
    await s.model.show(recording: id)
    return id
  }

  func testConfirmingOneSlotLeavesTheOtherStaleSlotsWaiting() async throws {
    let s = try setup()
    let id = try await twoStaleSlots(s)
    XCTAssertEqual(s.model.links["1"]?.needsConfirmation, true)
    XCTAssertEqual(s.model.links["2"]?.needsConfirmation, true)
    let confirmed = await s.model.confirmStale(
      slot: "1", expecting: try pending(s.model, "1"),
      names: s.model.links["1"]?.pendingNames ?? [:], on: try ctx(s.model))
    XCTAssertTrue(confirmed)
    XCTAssertEqual(s.model.links["1"]?.assigned?.name, "Anna")
    XCTAssertEqual(s.model.links["2"]?.needsConfirmation, true)
    XCTAssertEqual(try s.history.assignments(for: id).filter(\.stale).map(\.speakerSlot), ["2"])
  }

  func testConfirmAndResetOnAnOlderLayoutChangeNothing() async throws {
    let s = try setup()
    let id = try await twoStaleSlots(s)
    let seen = try ctx(s.model)
    let shown = try pending(s.model, "1")
    var changed = try XCTUnwrap(try s.history.load(id))
    changed.segments[1] = TranscriptSegment(start: 1, end: 2.7, text: "Hi", speakerID: "2")
    try s.history.replace(id, transcript: changed)
    let before = try s.history.assignments(for: id)

    let confirmed = await s.model.confirmStale(slot: "1", expecting: shown, names: [:], on: seen)
    let reset = await s.model.reset(slot: "1", on: seen)
    XCTAssertEqual([confirmed, reset], [false, false])
    XCTAssertEqual(try s.history.assignments(for: id), before)
  }

  func testAStaleSlotThatIsGoneFromTheRecordCannotBeConfirmed() async throws {
    let s = try setup()
    let id = try await twoStaleSlots(s)
    var changed = try XCTUnwrap(try s.history.load(id))
    changed.segments = changed.segments.filter { $0.speakerID != "2" }
    try s.history.replace(id, transcript: changed)
    await s.model.show(recording: id)
    let confirmed = await s.model.confirmStale(
      slot: "2", expecting: ["manual_assign:ANYONE"], names: [:], on: try ctx(s.model))
    XCTAssertFalse(confirmed)
    XCTAssertEqual(s.model.failure, "speaker-link.error-changed")
  }

  func testLinksReadForAnOlderLayoutNameNobodyOnTheNewTranscript() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first)
    _ = await s.model.assign(slot: "1", person: anna.id, on: try ctx(s.model))
    let shown = s.model.shownContext
    XCTAssertEqual(s.model.profileNames(typed: [:], shownOn: shown), ["1": "Anna"])
    var final = try XCTUnwrap(try s.history.load(id))
    final.segments[1] = TranscriptSegment(start: 1, end: 2.5, text: "Hi", speakerID: "2")
    try s.history.replace(id, transcript: final)
    let newContext = SpeakerLinkContext(
      recording: id, layoutHash: SpeakerLayout.hash(of: final.segments))
    XCTAssertEqual(s.model.profileNames(typed: [:], shownOn: newContext), [:])
    XCTAssertEqual(s.model.profileNames(typed: [:], shownOn: nil), [:])
    let other = SpeakerLinkContext(recording: UUID(), layoutHash: try XCTUnwrap(shown?.layoutHash))
    XCTAssertEqual(s.model.profileNames(typed: [:], shownOn: other), [:])
  }

  func testAnActionMadeOnARecordThatIsNoLongerOpenWritesToNeitherRecord() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let first = try record(s.history)
    let second = try record(s.history)
    await s.model.show(recording: first)
    let anna = try XCTUnwrap(s.model.people.first)
    let seenOnFirst = try ctx(s.model)
    await s.model.show(recording: second)
    let done = await s.model.assign(slot: "1", person: anna.id, on: seenOnFirst)
    XCTAssertFalse(done)
    XCTAssertNil(s.model.failure, "A tap on a screen that is gone is dropped without a message")
    XCTAssertEqual(try s.history.assignmentRows(), 0)
  }

  func testUnavailableMicrophoneRetainsItsPickerTagUntilItReturns() {
    XCTAssertNil(WorkspaceView.missingMicrophoneTag(selected: "", availableIDs: []))
    XCTAssertEqual(
      WorkspaceView.missingMicrophoneTag(selected: "mic-a", availableIDs: ["mic-b"]), "mic-a")
    XCTAssertNil(WorkspaceView.missingMicrophoneTag(selected: "mic-a", availableIDs: ["mic-a"]))
    XCTAssertNil(WorkspaceView.missingMicrophoneTag(selected: "mic-b", availableIDs: ["mic-b"]))
  }

  func testPickerChoiceDoesNotLeakAcrossOffersOrRecordings() {
    let first = UUID()
    let alternative = UUID()
    let second = UUID()
    let context = SpeakerLinkContext(recording: UUID(), layoutHash: "layout")
    let otherContext = SpeakerLinkContext(recording: UUID(), layoutHash: "layout")
    let choice = SpeakerLinkRow.PersonSelection(
      context: context, offered: first, chosen: alternative)
    let enabled = [first, alternative, second]

    XCTAssertEqual(choice.value(context: context, offered: first, enabled: enabled), alternative)
    XCTAssertEqual(choice.value(context: context, offered: second, enabled: enabled), second)
    XCTAssertEqual(choice.value(context: otherContext, offered: first, enabled: enabled), first)
    XCTAssertNil(choice.value(context: context, offered: first, enabled: [first]))
    XCTAssertNil(choice.value(context: context, offered: second, enabled: [first]))
  }

  func testTheSnapshotHoldsOneLayoutAndItsRows() throws {
    let s = try setup()
    let id = try record(s.history)
    let layout = try XCTUnwrap(try s.history.layoutHash(for: id))
    let anna = UUID()
    try s.history.assignManual(recording: id, slot: "1", person: anna, layoutHash: layout)
    let snapshot = try XCTUnwrap(try s.history.linksSnapshot(for: id))
    XCTAssertEqual(snapshot.layoutHash, layout)
    XCTAssertEqual(snapshot.rows.map(\.personID), [anna])
    XCTAssertNil(try s.history.linksSnapshot(for: UUID()))
  }

  func testAFailedLinkAfterCreatingOffersThatProfileAndCreatesNoSecondOne() async throws {
    let s = try setup()
    let id = try record(s.history)
    let flaky = FlakyLinks(base: s.service)
    let model = SpeakerLinksModel(service: flaky)
    await model.show(recording: id)

    flaky.failNextAssign = true
    let first = await model.createAndAssign(name: "Clara", slot: "1", on: try ctx(model))
    XCTAssertFalse(first)
    XCTAssertEqual(model.failure, "speaker-link.error-partial")
    XCTAssertEqual(model.people.map(\.name), ["Clara"], "The profile is kept")
    let offered = try XCTUnwrap(model.preselected)
    XCTAssertEqual(offered.slot, "1")
    XCTAssertEqual(offered.person.name, "Clara")
    XCTAssertEqual(try s.history.assignmentRows(), 0)

    let linked = await model.assign(slot: "1", person: offered.person.id, on: try ctx(model))
    XCTAssertTrue(linked)
    XCTAssertNil(model.preselected)
    XCTAssertEqual(model.people.map(\.name), ["Clara"], "Exactly one profile")
    XCTAssertEqual(model.links["1"]?.assigned?.name, "Clara")
    XCTAssertEqual(flaky.createCalls, 1)
  }

  func testReopeningTheRecordKeepsTheProfileAndCreatesNothingUntilTheUserAsksAgain() async throws {
    let s = try setup()
    let id = try record(s.history)
    let flaky = FlakyLinks(base: s.service)
    let model = SpeakerLinksModel(service: flaky)
    await model.show(recording: id)
    flaky.failNextAssign = true
    _ = await model.createAndAssign(name: "Clara", slot: "1", on: try ctx(model))

    await model.show(recording: nil)
    await model.show(recording: id)
    XCTAssertNil(model.preselected, "Nothing is remembered between shows")
    XCTAssertEqual(model.people.map(\.name), ["Clara"], "The profile is in the list")
    XCTAssertEqual(flaky.createCalls, 1)

    let again = await model.createAndAssign(name: "Clara", slot: "1", on: try ctx(model))
    XCTAssertTrue(again, "Creating again is an explicit action")
    XCTAssertEqual(model.people.map(\.name), ["Clara", "Clara"])
  }

  func testAConfirmationCarriesWhatWasShownAndRefusesAChangedSet() async throws {
    let s = try setup()
    let id = try await twoStaleSlots(s)
    let boris = try XCTUnwrap(s.model.people.first { $0.name == "Boris" })
    let shown = try pending(s.model, "1")
    XCTAssertEqual(s.model.links["1"]?.pendingPeople.map(\.person?.name), ["Anna"])
    try s.history.assignManual(
      recording: id, slot: "1", person: boris.id, layoutHash: try ctx(s.model).layoutHash)
    let done = await s.model.confirmStale(
      slot: "1", expecting: shown, names: s.model.links["1"]?.pendingNames ?? [:],
      on: try ctx(s.model))
    XCTAssertFalse(done)
    XCTAssertEqual(s.model.failure, "speaker-link.error-changed")
    XCTAssertEqual(s.model.links["1"]?.assigned?.name, "Boris")
  }

  func testALinkWrittenBeforeAJournalAppendDoesNotNameTheGrownMeeting() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first)
    _ = await s.model.assign(slot: "1", person: anna.id, on: try ctx(s.model))
    try s.history.append(
      id, segments: [TranscriptSegment(start: 2, end: 3, text: "Last", speakerID: "2")], until: 3)
    await s.model.show(recording: id)
    XCTAssertEqual(s.model.profileNames(typed: [:], shownOn: s.model.shownContext), [:])
    XCTAssertEqual(s.model.links["1"]?.needsConfirmation, true)
    XCTAssertEqual(s.model.links["1"]?.pendingPeople.map(\.person?.name), ["Anna"])
    XCTAssertNil(s.model.links["1"]?.assigned)
  }

  func testAnUnfinishedDeletionIsFinishedBeforeALinkFromHistory() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    try s.service.create(name: "Boris", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first { $0.name == "Anna" })
    let boris = try XCTUnwrap(s.model.people.first { $0.name == "Boris" })
    _ = try s.history.beginPurge(
      scope: .person, person: anna.id, sample: nil, target: nil, removeNames: false,
      expectedImpact: nil)

    let linked = await s.model.assign(slot: "1", person: boris.id, on: try ctx(s.model))
    XCTAssertTrue(linked)
    XCTAssertEqual(try s.history.unfinishedPurges().count, 0, "The deletion was finished first")
    XCTAssertEqual(s.model.people.map(\.name), ["Boris"])
    XCTAssertEqual(s.model.links["1"]?.assigned?.name, "Boris")
  }

  func testALinkToAPersonWhoseDeletionIsFinishedFirstIsRefused() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history)
    await s.model.show(recording: id)
    let anna = try XCTUnwrap(s.model.people.first)
    let seen = try ctx(s.model)
    _ = try s.history.beginPurge(
      scope: .person, person: anna.id, sample: nil, target: nil, removeNames: false,
      expectedImpact: nil)
    let linked = await s.model.assign(slot: "1", person: anna.id, on: seen)
    XCTAssertFalse(linked)
    XCTAssertEqual(try s.history.assignmentRows(), 0)
    XCTAssertNotNil(s.model.failure)
  }

  func testASavedLinkStaysASuccessWhenTheReadAfterItFails() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let id = try record(s.history)
    let flaky = FlakyLinks(base: s.service)
    let model = SpeakerLinksModel(service: flaky)
    await model.show(recording: id)
    let anna = try XCTUnwrap(model.people.first)
    let seen = try ctx(model)
    flaky.failReads = true
    let result = await model.assign(slot: "1", person: anna.id, on: seen)
    XCTAssertTrue(result, "The link was written")
    XCTAssertEqual(model.failure, "speaker-link.error-refresh")
    XCTAssertEqual(try rows(s.history, id), ["1:manual_assign"])
  }

  func testThePartialResultOfARecordThatIsNoLongerShownIsDropped() async throws {
    let s = try setup()
    let first = try record(s.history)
    let second = try record(s.history)
    let flaky = FlakyLinks(base: s.service)
    let model = SpeakerLinksModel(service: flaky)
    await model.show(recording: first)
    model.beginCreation(slot: "1")
    let seen = try ctx(model)

    let started = expectation(description: "the link write started")
    let release = DispatchSemaphore(value: 0)
    flaky.failNextAssign = true
    flaky.onAssign = {
      started.fulfill()
      release.wait()
    }
    let pending = Task { await model.createAndAssign(name: "Clara", slot: "1", on: seen) }
    await fulfillment(of: [started], timeout: 5)
    flaky.onAssign = nil
    await model.show(recording: second)
    release.signal()
    _ = await pending.value

    XCTAssertEqual(model.recording, second)
    XCTAssertNil(model.preselected, "The offer belongs to the first record")
    XCTAssertNil(model.failure)
    XCTAssertNil(model.creatingSlot)
  }

  func testTheFormOfANewPersonClosesWhenTheProfileWasCreatedEvenIfTheLinkFailed() async throws {
    let s = try setup()
    let id = try record(s.history)
    let flaky = FlakyLinks(base: s.service)
    let model = SpeakerLinksModel(service: flaky)
    await model.show(recording: id)
    model.beginCreation(slot: "1")
    flaky.failNextAssign = true
    _ = await model.createAndAssign(name: "Clara", slot: "1", on: try ctx(model))
    XCTAssertNil(model.creatingSlot, "The form must not reopen with the same name")
    XCTAssertEqual(model.preselected?.person.name, "Clara")

    model.beginCreation(slot: "2")
    let done = await model.createAndAssign(name: "Dina", slot: "2", on: try ctx(model))
    XCTAssertTrue(done)
    XCTAssertNil(model.creatingSlot)
  }

  func testAFailedCreationWithoutAProfileKeepsTheFormOpen() async throws {
    let s = try setup()
    let id = try record(s.history)
    await s.model.show(recording: id)
    s.model.beginCreation(slot: "1")
    let done = await s.model.createAndAssign(name: "  ", slot: "1", on: try ctx(s.model))
    XCTAssertFalse(done)
    XCTAssertEqual(s.model.creatingSlot, "1")
  }

  func testALateReadOfAnotherRecordIsDropped() async throws {
    let s = try setup()
    try s.service.create(name: "Anna", isSelf: false)
    let first = try record(s.history)
    let second = try record(s.history)
    let gated = FlakyLinks(base: s.service)
    let model = SpeakerLinksModel(service: gated)
    await model.show(recording: first)
    let anna = try XCTUnwrap(model.people.first)
    _ = await model.assign(slot: "1", person: anna.id, on: try ctx(model))
    XCTAssertEqual(model.links["1"]?.assigned?.name, "Anna")

    let started = expectation(description: "read of the first record started")
    let release = DispatchSemaphore(value: 0)
    gated.onRead = { id in
      guard id == first else { return }
      started.fulfill()
      release.wait()
    }
    let pending = Task { await model.show(recording: first) }
    await fulfillment(of: [started], timeout: 5)
    gated.onRead = nil
    await model.show(recording: second)
    release.signal()
    await pending.value
    XCTAssertEqual(model.recording, second)
    XCTAssertEqual(model.links, [:], "The links of the first record must not show on the second")
  }
}

final class FlakyLinks: SpeakerLinking, @unchecked Sendable {
  private let base: PeopleService
  var failReads = false
  var failNextAssign = false
  private(set) var createCalls = 0
  var onRead: (@Sendable (UUID) -> Void)?
  var onAssign: (@Sendable () -> Void)?

  init(base: PeopleService) { self.base = base }

  struct Failure: Error {}

  func snapshot(recording: UUID) throws -> SpeakerLinkSnapshot? {
    onRead?(recording)
    if failReads { throw Failure() }
    return try base.snapshot(recording: recording)
  }
  func assign(_ context: SpeakerLinkContext, slot: String, person: UUID) throws {
    onAssign?()
    if failNextAssign {
      failNextAssign = false
      throw Failure()
    }
    try base.assign(context, slot: slot, person: person)
  }
  func reject(_ context: SpeakerLinkContext, slot: String, person: UUID) throws {
    try base.reject(context, slot: slot, person: person)
  }
  func acceptSuggestion(_ context: SpeakerLinkContext, slot: String, person: UUID, runID: String)
    throws
  {
    try base.acceptSuggestion(context, slot: slot, person: person, runID: runID)
  }
  func rejectSuggestion(_ context: SpeakerLinkContext, slot: String, person: UUID, runID: String)
    throws
  {
    try base.rejectSuggestion(context, slot: slot, person: person, runID: runID)
  }
  func reset(_ context: SpeakerLinkContext, slot: String) throws {
    try base.reset(context, slot: slot)
  }
  func createProfile(name: String, for context: SpeakerLinkContext, slot: String) throws
    -> PersonChoice
  {
    createCalls += 1
    return try base.createProfile(name: name, for: context, slot: slot)
  }
  func confirmStale(
    _ context: SpeakerLinkContext, slot: String, expecting: Set<String>, names: [UUID: String]
  ) throws {
    try base.confirmStale(context, slot: slot, expecting: expecting, names: names)
  }
}
