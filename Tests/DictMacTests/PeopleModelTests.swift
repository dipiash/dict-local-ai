import DictApplication
import DictCore
import Foundation
import XCTest

@testable import DictLocalAI
@testable import DictStorage

@MainActor
final class PeopleModelTests: IsolatedTestCase {
  private let embeddingModel = EmbeddingModelRecord(
    modelID: "test-model", family: "test", revision: "r",
    weightsSHA256: String(repeating: "a", count: 64),
    dimension: 4, frontendHash: "f", runtime: "test")
  private let consent = ConsentStatement(
    statementVersion: "1", locale: "en", subject: .selfPerson, scope: "recognize on this Mac")

  private struct Setup {
    let folder: URL
    let history: RecordingStore
    let keys: InMemoryVoiceKeyProvider
    let model: PeopleModel
    let seed: VoiceDataCoordinator
    var peopleFolder: URL { PeopleDirectory.url(dataDirectory: folder) }
  }

  private func setup() throws -> Setup {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-people-model-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
    let keys = InMemoryVoiceKeyProvider()
    let seed = VoiceDataCoordinator(
      directory: PeopleDirectory.url(dataDirectory: folder), history: history, keyProvider: keys,
      sealer: AESGCMVoiceSampleSealer())
    return Setup(
      folder: folder, history: history, keys: keys,
      model: PeopleModel(service: PeopleService.make(folder, history, keys)), seed: seed)
  }

  private func recording(_ history: RecordingStore, names: [String: String] = [:]) throws -> (
    id: UUID, layout: String
  ) {
    var document = FileTranscript(source: "Meeting", duration: 4)
    document.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Hello there", speakerID: "1"),
      TranscriptSegment(start: 1, end: 2, text: "Hi", speakerID: "2"),
    ]
    document.speakerNames = names
    let id = try history.create(document, category: .meeting)
    return (id, try XCTUnwrap(try history.layoutHash(for: id)))
  }

  private func row(_ model: PeopleModel, _ name: String) throws -> PersonRow {
    try XCTUnwrap(model.rows.first { $0.name == name }, "No row named \(name)")
  }

  func testOpeningTheScreenAndReadingNeverCreateThePeopleFolder() async throws {
    let s = try setup()
    await s.model.reload()
    await s.model.reload()
    XCTAssertTrue(s.model.loaded)
    XCTAssertEqual(s.model.rows, [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: PeopleDirectory.lockURL(for: s.peopleFolder).path))
  }

  func testTheFirstProfileCreatesTheFolderPrivatelyAndNeedsNoKey() async throws {
    let s = try setup()
    await s.model.reload()
    let created = await s.model.addPerson(name: "Anna")
    XCTAssertTrue(created)
    XCTAssertTrue(FileManager.default.fileExists(atPath: s.peopleFolder.path))
    XCTAssertTrue(PeopleDirectory.isExcludedFromBackup(s.peopleFolder))
    let mode =
      try FileManager.default.attributesOfItem(atPath: s.peopleFolder.path)[.posixPermissions]
      as? Int
    XCTAssertEqual(mode, 0o700)
    XCTAssertEqual(s.keys.createCount, 0, "Profiles without samples must not create a key")
    XCTAssertEqual(s.model.rows.map(\.name), ["Anna"])
  }

  func testASampleIsRefusedWhileTheKeyIsDeniedAndProfilesNeedNoKey() throws {
    let provider = InMemoryVoiceKeyProvider()
    provider.force(.denied)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-nokey-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let store = try PeopleStore(
      directory: folder, keyProvider: provider, sealer: AESGCMVoiceSampleSealer())
    try store.registerModel(embeddingModel)
    let person = try store.createPerson(name: "Anna")
    XCTAssertThrowsError(
      try store.addSample(
        person: person.id, modelID: embeddingModel.modelID, vector: [1, 2, 3, 4],
        netSpeechSeconds: 9, source: .microphone, consent: consent)
    ) { XCTAssertEqual($0 as? PeopleStoreError, .keyDenied) }
    XCTAssertEqual(try store.samples(of: person.id), [])
    XCTAssertEqual(
      PeopleModel.message(for: PeopleStoreError.keyDenied), "people.error-key-denied")
  }

  func testCreateRenameAndDisableSurviveAReload() async throws {
    let s = try setup()
    await s.model.addPerson(name: "  Anna  ")
    XCTAssertEqual(s.model.rows.map(\.name), ["Anna"], "The name is trimmed")
    let id = try row(s.model, "Anna").id
    let renamed = await s.model.rename(id, to: " Anya ")
    XCTAssertTrue(renamed)
    await s.model.setEnabled(id, false)
    XCTAssertEqual(try row(s.model, "Anya").enabled, false)

    let fresh = PeopleModel(service: PeopleService.make(s.folder, s.history, s.keys))
    await fresh.reload()
    XCTAssertEqual(fresh.rows, s.model.rows)
    await s.model.setEnabled(id, true)
    XCTAssertEqual(try row(s.model, "Anya").enabled, true)
  }

  func testAnEmptyNameIsRefusedWithAMessageAndNothingIsCreated() async throws {
    let s = try setup()
    let created = await s.model.addPerson(name: "   ")
    XCTAssertFalse(created)
    XCTAssertEqual(s.model.failure, "people.error-name-required")
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path))
    await s.model.addPerson(name: "Anna")
    let id = try row(s.model, "Anna").id
    let renamed = await s.model.rename(id, to: "")
    XCTAssertFalse(renamed)
    XCTAssertEqual(try row(s.model, "Anna").id, id)
  }

  func testSearchFiltersByNameIgnoringCase() async throws {
    let s = try setup()
    for name in ["Anna", "Boris", "annette"] { await s.model.addPerson(name: name) }
    XCTAssertEqual(
      PeopleModel.visibleRows(s.model.rows, query: "ANN").map(\.name), ["Anna", "annette"])
    XCTAssertEqual(PeopleModel.visibleRows(s.model.rows, query: "  ").count, 3)
    XCTAssertEqual(PeopleModel.visibleRows(s.model.rows, query: "zzz"), [])
  }

  func testThereIsOneMeProfileAndItStartsUnconfirmed() async throws {
    let s = try setup()
    XCTAssertFalse(s.model.hasSelf)
    let first = await s.model.addSelf(name: "Me")
    XCTAssertTrue(first)
    XCTAssertTrue(s.model.hasSelf)
    let me = try row(s.model, "Me")
    XCTAssertTrue(me.isSelf)
    XCTAssertFalse(me.voiceConfirmed)
    let second = await s.model.addSelf(name: "Me again")
    XCTAssertFalse(second)
    XCTAssertNotNil(s.model.failure)
    XCTAssertEqual(s.model.rows.map(\.name), ["Me"])
  }

  func testAddingOrRemovingASampleResetsTheVoiceConfirmationOfMe() async throws {
    let s = try setup()
    await s.model.addSelf(name: "Me")
    let people = try s.seed.people()
    try people.registerModel(embeddingModel)
    let id = try row(s.model, "Me").id
    func add() throws -> VoiceSampleRecord {
      try people.addSample(
        person: id, modelID: embeddingModel.modelID, vector: [1, 2, 3, 4], netSpeechSeconds: 9,
        source: .microphone, consent: consent)
    }
    let first = try add()
    try people.markSelfVerified(id, modelID: embeddingModel.modelID)
    await s.model.reload()
    XCTAssertTrue(try row(s.model, "Me").voiceConfirmed)
    XCTAssertEqual(try row(s.model, "Me").samples.map(\.id), [first.id])

    _ = try add()
    await s.model.reload()
    XCTAssertFalse(try row(s.model, "Me").voiceConfirmed, "Adding a sample resets the check")

    try people.markSelfVerified(id, modelID: embeddingModel.modelID)
    await s.model.reload()
    XCTAssertTrue(try row(s.model, "Me").voiceConfirmed)
    let revoked = await s.model.revokeSample(first.id)
    XCTAssertTrue(revoked)
    XCTAssertFalse(try row(s.model, "Me").voiceConfirmed, "Removing a sample resets the check")
    XCTAssertEqual(try row(s.model, "Me").samples.count, 1)
  }

  func testTheSampleListIsEmptyWithoutEnrollmentAndShowsSamplesWhenTheyExist() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    XCTAssertEqual(try row(s.model, "Anna").samples, [])
    XCTAssertTrue(try row(s.model, "Anna").canBeMerged)
    let people = try s.seed.people()
    try people.registerModel(embeddingModel)
    _ = try people.addSample(
      person: try row(s.model, "Anna").id, modelID: embeddingModel.modelID, vector: [1, 2, 3, 4],
      netSpeechSeconds: 12.5, source: .fileRange, consent: consent)
    await s.model.reload()
    let samples = try row(s.model, "Anna").samples
    XCTAssertEqual(samples.map(\.source), [.fileRange])
    XCTAssertEqual(samples.map(\.seconds), [12.5])
    XCTAssertFalse(try row(s.model, "Anna").canBeMerged, "A profile with samples cannot be merged")
  }

  private func delete(_ s: Setup, _ id: UUID, removeNames: Bool) async -> ConfirmResult {
    await s.model.loadDeletionPreview(for: id)
    return await s.model.confirmDelete(id, removeNames: removeNames)
  }

  func testDeleteShowsTheLinkedRecordsAndAppliesTheNamePolicyToEveryAssignmentKind() async throws {
    for removeNames in [false, true] {
      let label = "removeNames=\(removeNames)"
      let s = try setup()
      await s.model.addPerson(name: "Anna")
      await s.model.addPerson(name: "Boris")
      let anna = try row(s.model, "Anna").id
      let boris = try row(s.model, "Boris").id
      let people = try s.seed.people()
      try people.registerModel(embeddingModel)
      let one = try recording(s.history)
      let two = try recording(s.history)
      let three = try recording(s.history)
      let four = try recording(s.history)
      try s.seed.assignManual(recording: one.id, slot: "1", person: anna, layoutHash: one.layout)
      try s.seed.rejectCandidate(recording: one.id, slot: "2", person: anna, layoutHash: one.layout)
      let run = try s.history.beginMatchingRun(
        recording: two.id, slot: "1", modelID: embeddingModel.modelID)
      let generation = try XCTUnwrap(try people.person(id: anna)).generation
      try s.seed.commitAutoResult(
        run, person: anna, expectedGeneration: generation, modelID: embeddingModel.modelID,
        mode: .suggested)
      try s.seed.assignManual(
        recording: three.id, slot: "1", person: boris, layoutHash: three.layout)
      try s.seed.rejectCandidate(
        recording: four.id, slot: "1", person: anna, layoutHash: four.layout)
      XCTAssertEqual(
        try s.history.assignments(for: four.id).map(\.kind), [.manualReject], "Seed: \(label)")
      XCTAssertEqual(
        try s.history.assignments(for: two.id).map(\.kind), [.auto], "Seed: \(label)")

      await s.model.loadDeletionPreview(for: anna)
      XCTAssertEqual(
        s.model.deletionPreview, DeletionPreview(person: anna, recordings: 3),
        "Three records are linked to Anna: \(label)")
      let result = await s.model.confirmDelete(anna, removeNames: removeNames)
      XCTAssertEqual(result, .done, label)

      XCTAssertEqual(s.model.rows.map(\.name), ["Boris"], label)
      XCTAssertEqual(try s.history.assignmentRows(person: anna), 0, label)
      XCTAssertEqual(
        try s.history.load(one.id)?.speakerNames["1"], removeNames ? nil : "Anna", label)
      XCTAssertNil(
        try s.history.load(one.id)?.speakerNames["2"], "A rejection leaves no name: \(label)")
      XCTAssertEqual(try s.history.assignments(for: two.id), [], "The auto row is gone: \(label)")
      XCTAssertNil(try s.history.load(two.id)?.speakerNames["1"], label)
      XCTAssertEqual(
        try s.history.assignments(for: four.id), [], "The lone rejection is gone: \(label)")
      XCTAssertNil(try s.history.load(four.id)?.speakerNames["1"], label)
      XCTAssertEqual(
        try s.history.assignments(for: three.id).count, 1, "Boris keeps his link: \(label)")
    }
  }

  func testDeletingAnUnknownProfileFailsWithAMessage() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let result = await delete(s, UUID(), removeNames: false)
    XCTAssertEqual(result, .failed)
    XCTAssertEqual(s.model.failure, "people.error-not-found")
    XCTAssertEqual(s.model.rows.count, 1)
  }

  func testDeleteIsRefusedWithoutACountForThatProfile() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let id = try row(s.model, "Anna").id
    let result = await s.model.confirmDelete(id, removeNames: false)
    XCTAssertEqual(result, .failed, "No count was read, so nothing may be confirmed")
    XCTAssertEqual(s.model.rows.count, 1)
  }

  func testDeleteAsksAgainWhenAnotherRecordGotLinkedAfterTheCount() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let anna = try row(s.model, "Anna").id
    let one = try recording(s.history)
    try s.seed.assignManual(recording: one.id, slot: "1", person: anna, layoutHash: one.layout)
    await s.model.loadDeletionPreview(for: anna)
    XCTAssertEqual(s.model.deletionPreview?.recordings, 1)
    let two = try recording(s.history)
    try s.seed.assignManual(recording: two.id, slot: "1", person: anna, layoutHash: two.layout)

    let first = await s.model.confirmDelete(anna, removeNames: false)
    XCTAssertEqual(first, .needsReconfirmation)
    XCTAssertEqual(s.model.deletionPreview?.recordings, 2, "The dialog shows the new number")
    XCTAssertEqual(s.model.failure, "people.error-impact-changed")
    XCTAssertEqual(s.model.rows.count, 1, "Nothing was deleted")
    XCTAssertEqual(try s.history.unfinishedPurges().count, 0)
    let second = await s.model.confirmDelete(anna, removeNames: false)
    XCTAssertEqual(second, .done)
    XCTAssertEqual(s.model.rows, [])
  }

  func testACountThatCannotBeReadKeepsTheDeleteButtonOffAndShowsTheError() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let id = try row(s.model, "Anna").id
    let gated = GatedService(PeopleService.make(s.folder, s.history, s.keys))
    gated.linkedFailure = PeopleStoreError.busy
    let model = PeopleModel(service: gated)
    await model.reload()
    await model.loadDeletionPreview(for: id)
    XCTAssertNil(model.deletionPreview)
    XCTAssertEqual(model.previewFailure, "people.error-busy")
    let result = await model.confirmDelete(id, removeNames: false)
    XCTAssertEqual(result, .failed)
    XCTAssertEqual(model.rows.count, 1)
  }

  private func mergeSetup() async throws -> (
    s: Setup, dup: UUID, real: UUID, a: (id: UUID, layout: String), b: (id: UUID, layout: String)
  ) {
    let s = try setup()
    await s.model.addPerson(name: "Dup")
    await s.model.addPerson(name: "Real")
    let dup = try row(s.model, "Dup").id
    let real = try row(s.model, "Real").id
    let a = try recording(s.history)
    let b = try recording(s.history)
    try s.seed.assignManual(recording: a.id, slot: "1", person: dup, layoutHash: a.layout)
    try s.seed.assignManual(recording: b.id, slot: "1", person: dup, layoutHash: b.layout)
    try s.seed.rejectCandidate(recording: b.id, slot: "1", person: real, layoutHash: b.layout)
    return (s, dup, real, a, b)
  }

  func testMergeMovesTheLinksAndOnlyProfilesWithoutSamplesCanBeTheSource() async throws {
    let m = try await mergeSetup()
    let s = m.s
    await s.model.addSelf(name: "Me")
    XCTAssertTrue(try row(s.model, "Dup").canBeMerged)
    XCTAssertFalse(try row(s.model, "Me").canBeMerged, "Me is never merged away")

    await s.model.loadMergePreview(source: m.dup, target: m.real)
    XCTAssertEqual(s.model.mergePreview, MergePreview(source: m.dup, target: m.real, conflicts: 1))
    let merged = await s.model.confirmMerge(source: m.dup, target: m.real)
    XCTAssertEqual(merged, .done)
    XCTAssertEqual(s.model.rows.map(\.name).sorted(), ["Me", "Real"])
    XCTAssertEqual(try s.history.assignments(for: m.a.id).map(\.personID), [m.real])
    XCTAssertEqual(try s.history.assignments(for: m.b.id), [])

    let people = try s.seed.people()
    try people.registerModel(embeddingModel)
    _ = try people.addSample(
      person: m.real, modelID: embeddingModel.modelID, vector: [1, 2, 3, 4], netSpeechSeconds: 9,
      source: .microphone, consent: consent)
    await s.model.addPerson(name: "Dup2")
    let dup2 = try row(s.model, "Dup2").id
    await s.model.loadMergePreview(source: m.real, target: dup2)
    let withSamples = await s.model.confirmMerge(source: m.real, target: dup2)
    XCTAssertEqual(withSamples, .failed, "A source with samples is refused")
    XCTAssertEqual(s.model.failure, "people.error-merge-samples")
    XCTAssertTrue(s.model.rows.contains { $0.id == m.real })
  }

  func testMergeIsRefusedUntilTheCountOfThatPairWasRead() async throws {
    let m = try await mergeSetup()
    let early = await m.s.model.confirmMerge(source: m.dup, target: m.real)
    XCTAssertEqual(early, .failed)
    await m.s.model.loadMergePreview(source: m.dup, target: m.real)
    let other = try await { () -> UUID in
      await m.s.model.addPerson(name: "Other")
      return try row(m.s.model, "Other").id
    }()
    let wrongPair = await m.s.model.confirmMerge(source: m.dup, target: other)
    XCTAssertEqual(wrongPair, .failed, "The count belongs to another target")
    XCTAssertEqual(m.s.model.rows.count, 3)
  }

  func testMergeAsksAgainWhenTheConflictCountChangedAfterTheDialogShowedIt() async throws {
    let m = try await mergeSetup()
    await m.s.model.loadMergePreview(source: m.dup, target: m.real)
    XCTAssertEqual(m.s.model.mergePreview?.conflicts, 1)
    let c = try recording(m.s.history)
    try m.s.seed.assignManual(recording: c.id, slot: "1", person: m.dup, layoutHash: c.layout)
    try m.s.seed.rejectCandidate(recording: c.id, slot: "1", person: m.real, layoutHash: c.layout)

    let first = await m.s.model.confirmMerge(source: m.dup, target: m.real)
    XCTAssertEqual(first, .needsReconfirmation)
    XCTAssertEqual(m.s.model.mergePreview?.conflicts, 2)
    XCTAssertTrue(m.s.model.rows.contains { $0.id == m.dup }, "Nothing was merged")
    XCTAssertEqual(try m.s.history.assignments(for: c.id).count, 2)
    let second = await m.s.model.confirmMerge(source: m.dup, target: m.real)
    XCTAssertEqual(second, .done)
    XCTAssertEqual(try m.s.history.assignments(for: c.id), [])
  }

  func testAnAnswerForAnEarlierTargetNeverReplacesTheCurrentOne() async throws {
    let m = try await mergeSetup()
    await m.s.model.addPerson(name: "Other")
    let other = try row(m.s.model, "Other").id
    let gated = GatedService(PeopleService.make(m.s.folder, m.s.history, m.s.keys))
    let model = PeopleModel(service: gated)
    await model.reload()
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let dup = m.dup
    let real = m.real
    gated.onConflicts = { target in
      guard target == real else { return }
      entered.signal()
      waitFor(release)
    }
    let first = Task { await model.loadMergePreview(source: dup, target: real) }
    await Task.detached { waitFor(entered) }.value
    await model.loadMergePreview(source: dup, target: other)
    release.signal()
    await first.value
    XCTAssertEqual(
      model.mergePreview, MergePreview(source: dup, target: other, conflicts: 0),
      "The late answer for Real must not replace the one for Other")
    let wrong = await model.confirmMerge(source: dup, target: real)
    XCTAssertEqual(wrong, .failed)
  }

  func testALateAnswerToTheConfirmationNeverReplacesTheCurrentDialog() async throws {
    let m = try await mergeSetup()
    await m.s.model.addPerson(name: "Other")
    let other = try row(m.s.model, "Other").id
    let gated = GatedService(PeopleService.make(m.s.folder, m.s.history, m.s.keys))
    let model = PeopleModel(service: gated)
    await model.reload()
    let dup = m.dup
    let real = m.real
    await model.loadMergePreview(source: dup, target: real)
    let c = try recording(m.s.history)
    try m.s.seed.assignManual(recording: c.id, slot: "1", person: dup, layoutHash: c.layout)
    try m.s.seed.rejectCandidate(recording: c.id, slot: "1", person: real, layoutHash: c.layout)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    gated.onMerge = {
      entered.signal()
      waitFor(release)
    }
    let confirm = Task { await model.confirmMerge(source: dup, target: real) }
    await Task.detached { waitFor(entered) }.value
    await model.loadMergePreview(source: dup, target: other)
    release.signal()
    let result = await confirm.value
    XCTAssertEqual(result, .needsReconfirmation)
    XCTAssertEqual(
      model.mergePreview, MergePreview(source: dup, target: other, conflicts: 0),
      "The late answer for the earlier target must not replace the current preview")
    XCTAssertNil(model.failure, "No message of the old dialog may stay")
    XCTAssertTrue(model.rows.contains { $0.id == dup }, "Nothing was merged")
  }

  func testACountThatCannotBeReadKeepsTheMergeButtonOffAndShowsTheError() async throws {
    let m = try await mergeSetup()
    let gated = GatedService(PeopleService.make(m.s.folder, m.s.history, m.s.keys))
    gated.conflictsFailure = PeopleStoreError.busy
    let model = PeopleModel(service: gated)
    await model.reload()
    await model.loadMergePreview(source: m.dup, target: m.real)
    XCTAssertNil(model.mergePreview)
    XCTAssertEqual(model.previewFailure, "people.error-busy")
    let result = await model.confirmMerge(source: m.dup, target: m.real)
    XCTAssertEqual(result, .failed)
    XCTAssertEqual(model.rows.count, 2)
  }

  func testMergingAProfileIntoItselfIsRefused() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let id = try row(s.model, "Anna").id
    await s.model.loadMergePreview(source: id, target: id)
    let merged = await s.model.confirmMerge(source: id, target: id)
    XCTAssertEqual(merged, .failed)
    XCTAssertEqual(s.model.rows.count, 1)
  }

  func testAnUnfinishedDeletionIsFinishedWhenTheScreenLoads() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let anna = try row(s.model, "Anna").id
    let one = try recording(s.history)
    try s.seed.assignManual(recording: one.id, slot: "1", person: anna, layoutHash: one.layout)
    s.seed.faultInjection = { scope, step, phase in
      if scope == .person, step == 3, phase == .before { throw CocoaError(.userCancelled) }
    }
    XCTAssertThrowsError(try s.seed.deletePerson(anna, removeNames: false))
    XCTAssertEqual(try s.history.unfinishedPurges().count, 1)
    s.seed.faultInjection = nil

    let fresh = PeopleModel(service: PeopleService.make(s.folder, s.history, s.keys))
    await fresh.reload()
    XCTAssertEqual(fresh.rows, [])
    XCTAssertEqual(try s.history.unfinishedPurges().count, 0)
    XCTAssertEqual(try s.history.load(one.id)?.speakerNames["1"], "Anna")
  }

  func testDeleteAllThatDiedAfterRemovingTheFolderIsFinishedAndCreatingAProfileWorks() async throws
  {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let anna = try row(s.model, "Anna").id
    let one = try recording(s.history)
    try s.seed.assignManual(recording: one.id, slot: "1", person: anna, layoutHash: one.layout)
    s.seed.faultInjection = { scope, step, phase in
      if scope == .all, step == 4, phase == .before { throw CocoaError(.userCancelled) }
    }
    XCTAssertThrowsError(try s.seed.deleteAllVoiceData(removeNames: false))
    s.seed.faultInjection = nil
    s.seed.closePeople()
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path), "Folder is gone")
    XCTAssertEqual(try s.history.unfinishedPurges().count, 1, "The journal row is still there")

    let fresh = PeopleModel(service: PeopleService.make(s.folder, s.history, s.keys))
    await fresh.reload()
    XCTAssertEqual(try s.history.unfinishedPurges().count, 0, "Opening the screen finished it")
    XCTAssertNil(fresh.failure)
    XCTAssertEqual(fresh.rows, [])
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: s.peopleFolder.path), "Reading created no folder")
    XCTAssertEqual(try s.history.load(one.id)?.speakerNames["1"], "Anna")

    let created = await fresh.addPerson(name: "Boris")
    XCTAssertTrue(created, "Creating a profile is no longer blocked")
    XCTAssertEqual(fresh.rows.map(\.name), ["Boris"])
    XCTAssertTrue(FileManager.default.fileExists(atPath: s.peopleFolder.path))
  }

  func testFinishingADeleteAllThatDiedBeforeCleaningTheHistoryCreatesNoFolder() async throws {
    let s = try setup()
    s.seed.faultInjection = { scope, step, phase in
      if scope == .all, step == 2, phase == .before { throw CocoaError(.userCancelled) }
    }
    XCTAssertThrowsError(try s.seed.deleteAllVoiceData(removeNames: false))
    s.seed.faultInjection = nil
    XCTAssertEqual(try s.history.unfinishedPurges().count, 1)
    let model = PeopleModel(service: PeopleService.make(s.folder, s.history, s.keys))
    await model.reload()
    XCTAssertNil(model.failure)
    XCTAssertEqual(try s.history.unfinishedPurges().count, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path))
  }

  func testRenameAndToggleOnAStaleScreenNeverBringBackThePeopleFolder() async throws {
    let s = try setup()
    await s.model.addPerson(name: "Anna")
    let anna = try row(s.model, "Anna").id
    try s.seed.deleteAllVoiceData(removeNames: false)
    s.seed.closePeople()
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path))

    let renamed = await s.model.rename(anna, to: "Anya")
    XCTAssertFalse(renamed)
    XCTAssertEqual(s.model.failure, "people.error-not-found")
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path), "Rename")
    s.model.dismissFailure()
    await s.model.setEnabled(anna, false)
    XCTAssertEqual(s.model.failure, "people.error-not-found")
    XCTAssertFalse(FileManager.default.fileExists(atPath: s.peopleFolder.path), "Toggle")
  }

  func testASavedProfileStaysSavedWhenTheListCannotBeRefreshed() async throws {
    let s = try setup()
    let gated = GatedService(PeopleService.make(s.folder, s.history, s.keys))
    let model = PeopleModel(service: gated)
    gated.loadFailures = [CocoaError(.fileReadUnknown)]
    let created = await model.addPerson(name: "Anna")
    XCTAssertTrue(created, "The write succeeded, so the field may be cleared")
    XCTAssertEqual(model.failure, "people.error-refresh")
    await model.reload()
    XCTAssertEqual(model.rows.map(\.name), ["Anna"], "Exactly one profile, no duplicate")
  }

  func testAConfirmedDeleteIsDoneWhenTheListCannotBeRefreshed() async throws {
    let s = try setup()
    let gated = GatedService(PeopleService.make(s.folder, s.history, s.keys))
    let model = PeopleModel(service: gated)
    await model.addPerson(name: "Anna")
    let anna = try row(model, "Anna").id
    await model.loadDeletionPreview(for: anna)
    gated.loadFailures = [CocoaError(.fileReadUnknown)]
    let result = await model.confirmDelete(anna, removeNames: false)
    XCTAssertEqual(result, .done, "The dialog must close: the deletion happened")
    XCTAssertEqual(model.failure, "people.error-refresh")
    await model.reload()
    XCTAssertEqual(model.rows, [])
  }

  private func resourceKeys(_ language: String) throws -> Set<String> {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let file = root.appendingPathComponent("Resources/App/\(language).lproj/Localizable.strings")
    let text = try String(contentsOf: file, encoding: .utf8)
    return Set(
      text.split(separator: "\n").compactMap { line in
        line.hasPrefix("\"") ? line.dropFirst().split(separator: "\"").first.map(String.init) : nil
      })
  }

  func testStorageErrorsMapToLocalizedMessages() {
    let store: [PeopleStoreError] = [
      .busy, .replaced, .corrupt, .unsupportedVersion(9), .notFound, .dimensionMismatch,
      .invalid("display_name"), .keyAbsent, .keyDenied, .keyUnavailable, .decryptionFailed,
      .storage(code: 1),
    ]
    let data: [VoiceDataError] = [
      .anotherProcessIsPurging, .mergeSourceHasSamples, .sameProfile, .linksRemain,
      .keyStillPresent, .folderRemains, .deleteAllPending, .personPurgePending, .impactChanged(3),
    ]
    let errors: [Error] =
      store + data + [
        VoiceLinkError.blocked, VoiceLinkError.slotMissing, CocoaError(.fileNoSuchFile),
      ]
    let english = (try? resourceKeys("en")) ?? []
    let russian = (try? resourceKeys("ru")) ?? []
    XCTAssertFalse(english.isEmpty, "The resource file was not found")
    for error in errors {
      let key = PeopleModel.message(for: error)
      XCTAssertTrue(key.hasPrefix("people.error-"), "\(error): not a people.error-* key")
      XCTAssertTrue(english.contains(key), "\(key) is missing in the English resources")
      XCTAssertTrue(russian.contains(key), "\(key) is missing in the Russian resources")
    }
    XCTAssertEqual(PeopleModel.message(for: PeopleStoreError.busy), "people.error-busy")
    XCTAssertEqual(
      PeopleModel.message(for: PeopleStoreError.keyAbsent), "people.error-key-absent")
    XCTAssertEqual(
      PeopleModel.message(for: PeopleStoreError.keyUnavailable), "people.error-key-unavailable")
    XCTAssertEqual(
      PeopleModel.message(for: VoiceDataError.personPurgePending), "people.error-purge-pending")
    XCTAssertEqual(
      PeopleModel.message(for: VoiceDataError.mergeSourceHasSamples), "people.error-merge-samples")
  }
}

private func waitFor(_ semaphore: DispatchSemaphore) {
  _ = semaphore.wait(timeout: .now() + 5)
}

extension PeopleService {
  static func make(_ folder: URL, _ history: RecordingStore, _ keys: any VoiceKeyProvider)
    -> PeopleService
  {
    PeopleService(
      directory: PeopleDirectory.url(dataDirectory: folder), history: { history },
      keyProvider: keys, sealer: AESGCMVoiceSampleSealer())
  }
}

final class GatedService: PeopleServing, @unchecked Sendable {
  private let base: PeopleService
  var onConflicts: (@Sendable (UUID) -> Void)?
  var conflictsFailure: Error?
  var linkedFailure: Error?
  var onMerge: (@Sendable () -> Void)?

  init(_ base: PeopleService) { self.base = base }

  var loadFailures: [Error] = []

  func load() throws -> [PersonEntry] {
    if !loadFailures.isEmpty { throw loadFailures.removeFirst() }
    return try base.load()
  }
  func create(name: String, isSelf: Bool) throws { try base.create(name: name, isSelf: isSelf) }
  func rename(_ id: UUID, to name: String) throws { try base.rename(id, to: name) }
  func setEnabled(_ id: UUID, _ enabled: Bool) throws { try base.setEnabled(id, enabled) }
  func revokeSample(_ id: UUID) throws { try base.revokeSample(id) }
  func linkedRecordings(of id: UUID) throws -> Int {
    if let linkedFailure { throw linkedFailure }
    return try base.linkedRecordings(of: id)
  }
  func delete(_ id: UUID, removeNames: Bool, expectedRecordings: Int) throws {
    try base.delete(id, removeNames: removeNames, expectedRecordings: expectedRecordings)
  }
  func mergeConflicts(source: UUID, target: UUID) throws -> Int {
    onConflicts?(target)
    if let conflictsFailure { throw conflictsFailure }
    return try base.mergeConflicts(source: source, target: target)
  }
  func merge(source: UUID, into target: UUID, expectedConflicts: Int) throws {
    onMerge?()
    try base.merge(source: source, into: target, expectedConflicts: expectedConflicts)
  }
}
