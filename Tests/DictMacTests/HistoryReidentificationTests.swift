import DictCore
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI
@testable import DictStorage

final class HistoryReidentificationTests: IsolatedTestCase {
  private typealias Fixtures = HistoryVoiceFixtures
  private let modelID = VoiceProfileModel.id

  private final class World {
    let folder: URL
    let history: RecordingStore
    let coordinator: VoiceDataCoordinator
    let audio: URL
    var anna: PersonRecord!
    var boris: PersonRecord!

    init(modelID: String, profileModelID: String, borisIsSelf: Bool = false) throws {
      folder = try Fixtures.temporaryFolder()
      audio = folder.appendingPathComponent("Audio", isDirectory: true)
      try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
      history = try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3"))
      coordinator = VoiceDataCoordinator(
        directory: folder.appendingPathComponent("People", isDirectory: true), history: history,
        keyProvider: InMemoryVoiceKeyProvider(), sealer: AESGCMVoiceSampleSealer())
      let people = try coordinator.people()
      for id in Set([modelID, profileModelID]) {
        try people.registerModel(
          EmbeddingModelRecord(
            modelID: id, family: "test", revision: "r1",
            weightsSHA256: String(repeating: "a", count: 64), dimension: 4, frontendHash: "fh",
            runtime: "test"))
      }
      anna = try people.createPerson(name: "Anna")
      boris = try people.createPerson(name: "Boris", isSelf: borisIsSelf)
      for (person, vector) in [(anna!, [1, 0, 0, 0] as [Float]), (boris!, [0, 1, 0, 0])] {
        try people.addSample(
          person: person.id, modelID: profileModelID, vector: vector, netSpeechSeconds: 12,
          source: .fileRange,
          consent: ConsentStatement(
            statementVersion: "1", locale: "en", subject: .otherAttested, scope: "test"))
      }
      anna = try people.person(id: anna.id)
      boris = try people.person(id: boris.id)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    func record(withAudio: Bool = true, audioName: String? = nil) throws -> (
      id: UUID, layout: String
    ) {
      let name = audioName ?? "\(UUID().uuidString).wav"
      if withAudio {
        try Fixtures.writeWAV(
          Fixtures.voice(0.1, seconds: 12) + Fixtures.voice(0.2, seconds: 12),
          to: audio.appendingPathComponent(name))
      }
      var transcript = FileTranscript(source: "test", duration: 24)
      transcript.complete = true
      transcript.audioFile = name
      transcript.segments = [
        TranscriptSegment(start: 0, end: 6, text: "one", speakerID: "S1"),
        TranscriptSegment(start: 6, end: 12, text: "two", speakerID: "S1"),
        TranscriptSegment(start: 12, end: 24, text: "three", speakerID: "S2"),
      ]
      let id = try history.create(transcript, category: .file)
      return (id, try XCTUnwrap(try history.layoutHash(for: id)))
    }

    @discardableResult
    func meeting(withMicrophoneFile: Bool = true, withOwnerSlot: Bool = true) throws -> (
      id: UUID, layout: String
    ) {
      let main = "\(UUID().uuidString).wav"
      let microphone = "\(UUID().uuidString).wav"
      try Fixtures.writeWAV(
        Fixtures.voice(0.1, seconds: 12), to: audio.appendingPathComponent(main))
      try Fixtures.writeWAV(
        Fixtures.voice(0.2, seconds: 12) + Fixtures.voice(0.1, seconds: 12),
        to: audio.appendingPathComponent(microphone))
      var transcript = FileTranscript(source: "test", duration: 24)
      transcript.complete = true
      transcript.audioFile = main
      transcript.ownVoiceAudioFile = withMicrophoneFile ? microphone : nil
      transcript.segments = [
        TranscriptSegment(start: 0, end: 12, text: "far", speakerID: "S1", channel: "system"),
        TranscriptSegment(
          start: 0, end: 12, text: "near", speakerID: "mic-1", channel: "microphone"),
        TranscriptSegment(start: 12, end: 24, text: "mine", speakerID: "me", channel: "microphone"),
      ]
      if !withOwnerSlot { transcript.segments.removeLast() }
      let id = try history.create(transcript, category: .meeting)
      return (id, try XCTUnwrap(try history.layoutHash(for: id)))
    }

    @discardableResult
    func dictation(level: Float) throws -> UUID {
      let name = "\(UUID().uuidString).wav"
      try Fixtures.writeWAV(
        Fixtures.voice(level, seconds: 8), to: audio.appendingPathComponent(name))
      var transcript = FileTranscript(source: "Dictation", duration: 8)
      transcript.complete = true
      transcript.audioFile = name
      transcript.segments = [
        TranscriptSegment(start: 0, end: 4, text: "one", speakerID: "1", channel: "microphone"),
        TranscriptSegment(start: 4, end: 8, text: "two", speakerID: "1", channel: "microphone"),
      ]
      return try history.create(transcript, category: .dictation)
    }

    func speakers(_ id: UUID) throws -> [String?] {
      try XCTUnwrap(try history.load(id)).segments.map(\.speakerID)
    }

    func claim(
      _ id: UUID, ownerVector: [Float]? = [0, 1, 0, 0],
      whileEmbedding hook: (@Sendable () -> Void)? = nil
    ) throws -> Bool {
      let owner = ownerVector.map {
        OwnerVoiceReference(
          vectors: [$0],
          makeVoice: { SpeakerTurnVoice(analyzer: Fixtures.analyzer(whileEmbedding: hook)) })
      }
      return try DictationOwnerClaim(history: history, audioDirectory: audio, owner: owner).run(id)
    }

    private func reidentification(
      mode: AutoMode = .suggested, whileEmbedding hook: (@Sendable () -> Void)? = nil,
      afterRecordRead: (@Sendable (UUID) -> Void)? = nil,
      afterClaim: (@Sendable (UUID) -> Void)? = nil
    ) -> HistoryReidentification {
      var result = HistoryReidentification(
        history: history, coordinator: coordinator, audioDirectory: audio,
        voice: SpeakerTurnVoice(analyzer: Fixtures.analyzer(whileEmbedding: hook)), mode: mode)
      result.afterRecordRead = afterRecordRead
      result.afterClaim = afterClaim
      return result
    }

    func plan(
      afterRecordRead: (@Sendable (UUID) -> Void)? = nil, isCancelled: () -> Bool = { false }
    ) throws -> HistoryReidentification.Plan {
      try reidentification(afterRecordRead: afterRecordRead).plan(isCancelled: isCancelled)
    }

    func apply(
      _ plan: HistoryReidentification.Plan, isCancelled: () -> Bool = { false },
      afterClaim: (@Sendable (UUID) -> Void)? = nil
    ) throws -> Int {
      try reidentification(afterClaim: afterClaim).apply(plan, isCancelled: isCancelled)
    }

    func run(
      apply: Bool, mode: AutoMode = .suggested, whileEmbedding hook: (@Sendable () -> Void)? = nil,
      afterRecordRead: (@Sendable (UUID) -> Void)? = nil,
      recordings: Set<UUID>? = nil, isCancelled: () -> Bool = { false },
      progress: (Int, Int) -> Void = { _, _ in }
    ) throws -> Int {
      try reidentification(mode: mode, whileEmbedding: hook, afterRecordRead: afterRecordRead)
        .run(apply: apply, recordings: recordings, isCancelled: isCancelled, progress: progress)
    }

    func links(_ id: UUID) throws -> [String: SpeakerSlotLink] {
      let snapshot = try XCTUnwrap(try history.linksSnapshot(for: id))
      let people = try XCTUnwrap(try coordinator.existingPeople()).people().map {
        PersonChoice(id: $0.id, name: $0.displayName, enabled: $0.enabled, isSelf: $0.isSelf)
      }
      return SpeakerLinkResolver.links(
        SpeakerLinkSnapshot(
          recording: id, layoutHash: snapshot.layoutHash, assignments: snapshot.rows,
          people: people))
    }

    func rows(_ id: UUID) throws -> [String] {
      try history.assignments(for: id).map {
        "\($0.speakerSlot):\($0.kind.rawValue):\($0.mode?.rawValue ?? "-"):\($0.personID == anna.id ? "Anna" : "Boris")"
      }.sorted()
    }

    func seedAuto(_ id: UUID, slot: String, person: PersonRecord) throws {
      let run = try history.beginMatchingRun(
        recording: id, slot: slot, modelID: VoiceProfileModel.id)
      try coordinator.commitAutoResult(
        run, person: person.id, expectedGeneration: person.generation,
        modelID: VoiceProfileModel.id, mode: .suggested)
    }
  }

  private func world() throws -> World {
    try World(modelID: modelID, profileModelID: modelID)
  }

  func testEveryReplySlotGetsItsPersonAndASecondRunChangesNothing() throws {
    let w = try world()
    let record = try w.record()
    XCTAssertEqual(try w.run(apply: true), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna", "S2:auto:suggested:Boris"])
    XCTAssertEqual(try w.run(apply: true), 0)
  }

  func testADryRunCountsTheChangesAndWritesNothing() throws {
    let w = try world()
    let record = try w.record()
    XCTAssertEqual(try w.run(apply: false), 2)
    XCTAssertEqual(try w.rows(record.id), [])
    XCTAssertEqual(try w.run(apply: true), 2)
  }

  func testAManualLinkIsNeverChangedAndItsSlotIsNotCounted() throws {
    let w = try world()
    let record = try w.record()
    try w.coordinator.assignManual(
      recording: record.id, slot: "S1", person: w.boris.id, layoutHash: record.layout)
    XCTAssertEqual(try w.run(apply: true), 1)
    XCTAssertEqual(try w.rows(record.id), ["S1:manual_assign:-:Boris", "S2:auto:suggested:Boris"])
  }

  func testAPersonRejectedForTheSlotIsNotOfferedForIt() throws {
    let w = try world()
    let record = try w.record()
    try w.coordinator.rejectCandidate(
      recording: record.id, slot: "S1", person: w.anna.id, layoutHash: record.layout)
    XCTAssertEqual(try w.run(apply: true), 1)
    XCTAssertEqual(try w.rows(record.id), ["S1:manual_reject:-:Anna", "S2:auto:suggested:Boris"])
  }

  func testAnOlderAutomaticLinkIsReplacedByTheNewMatch() throws {
    let w = try world()
    let record = try w.record()
    try w.seedAuto(record.id, slot: "S1", person: w.boris)
    XCTAssertEqual(try w.run(apply: true), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna", "S2:auto:suggested:Boris"])
  }

  func testADryRunLeavesOutManualLinksAndRejectedPeopleToo() throws {
    let w = try world()
    let first = try w.record()
    let second = try w.record()
    try w.coordinator.assignManual(
      recording: first.id, slot: "S1", person: w.boris.id, layoutHash: first.layout)
    try w.coordinator.rejectCandidate(
      recording: second.id, slot: "S1", person: w.anna.id, layoutHash: second.layout)
    XCTAssertEqual(try w.run(apply: false), 2)
    XCTAssertEqual(try w.run(apply: true), 2)
  }

  func testAnAutomaticLinkThatNoLongerMatchesAnybodyIsRemoved() throws {
    let w = try world()
    let record = try w.record()
    try w.seedAuto(record.id, slot: "S1", person: w.boris)
    try w.coordinator.people().setEnabled(w.anna.id, false)
    XCTAssertEqual(try w.run(apply: true), 2)
    XCTAssertEqual(try w.rows(record.id), ["S2:auto:suggested:Boris"])
  }

  func testARecordWithoutItsAudioIsSkipped() throws {
    let w = try world()
    let gone = try w.record(withAudio: false, audioName: "gone.wav")
    let none = try w.record()
    try w.seedAuto(gone.id, slot: "S1", person: w.boris)
    XCTAssertEqual(try w.run(apply: true), 2)
    XCTAssertEqual(try w.rows(gone.id), ["S1:auto:suggested:Boris"])
    XCTAssertEqual(try w.rows(none.id).count, 2)
  }

  func testProfilesOfAnotherModelAreNotUsedAndNothingChanges() throws {
    let w = try World(modelID: modelID, profileModelID: "another-model")
    let record = try w.record()
    try w.seedAuto(record.id, slot: "S1", person: w.boris)
    XCTAssertEqual(try w.run(apply: true), 0)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Boris"])
  }

  func testTextTimesAndSpeakersOfTheRecordStayTheSame() throws {
    let w = try world()
    let record = try w.record()
    let before = try XCTUnwrap(try w.history.load(record.id))
    _ = try w.run(apply: true)
    let after = try XCTUnwrap(try w.history.load(record.id))
    XCTAssertEqual(after.segments, before.segments)
    XCTAssertEqual(after.speakerNames, before.speakerNames)
    XCTAssertEqual(try w.history.layoutHash(for: record.id), record.layout)
  }

  func testTheModeOfTheNewLinksIsTheOneAsked() throws {
    let w = try world()
    let record = try w.record()
    XCTAssertEqual(try w.run(apply: true, mode: .applied), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:applied:Anna", "S2:auto:applied:Boris"])
    XCTAssertEqual(try w.run(apply: true, mode: .suggested), 2)
  }

  func testARunLimitedToOneRecordLeavesTheOthersAlone() throws {
    let w = try world()
    let first = try w.record()
    let second = try w.record()
    XCTAssertEqual(try w.run(apply: true, recordings: [first.id]), 2)
    XCTAssertEqual(try w.rows(first.id).count, 2)
    XCTAssertEqual(try w.rows(second.id), [])
  }

  func testACancelledRunThrowsAndKeepsWhatWasAlreadyWritten() throws {
    let w = try world()
    let record = try w.record()
    let asked = Mutex(0)
    XCTAssertThrowsError(
      try w.run(
        apply: true,
        isCancelled: {
          asked.withLock { count -> Bool in
            count += 1
            return count > 2
          }
        })
    ) { XCTAssertEqual($0 as? HistoryReidentification.Cancelled, .init(written: 1)) }
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna"])
  }

  func testProgressCountsTheRecordsAndEndsAtTheTotal() throws {
    let w = try world()
    _ = try w.record()
    _ = try w.record()
    var seen: [[Int]] = []
    _ = try w.run(apply: false, progress: { seen.append([$0, $1]) })
    XCTAssertEqual(seen.first, [0, 2])
    XCTAssertEqual(seen.last, [2, 2])
  }

  func testASuggestionIsShownButNeverBecomesAName() throws {
    let w = try world()
    let record = try w.record()
    _ = try w.run(apply: true)
    let links = try w.links(record.id)
    XCTAssertEqual(links["S1"]?.suggested?.name, "Anna")
    XCTAssertEqual(links["S2"]?.suggested?.name, "Boris")
    XCTAssertEqual(SpeakerLinkResolver.profileNames(links: links, typed: [:]), [:])
  }

  func testAcceptingASuggestionMakesItAManualLinkAndTheNameAppears() throws {
    let w = try world()
    let record = try w.record()
    _ = try w.run(apply: true)
    try w.coordinator.assignManual(
      recording: record.id, slot: "S1", person: w.anna.id, layoutHash: record.layout)
    let links = try w.links(record.id)
    XCTAssertEqual(links["S1"]?.assigned?.name, "Anna")
    XCTAssertNil(links["S1"]?.suggested)
    XCTAssertEqual(SpeakerLinkResolver.profileNames(links: links, typed: [:])["S1"], "Anna")
    XCTAssertEqual(links["S2"]?.suggested?.name, "Boris", "The other slot keeps its suggestion")
  }

  func testRejectingASuggestionHidesItAndTheNextRunDoesNotOfferItAgain() throws {
    let w = try world()
    let record = try w.record()
    _ = try w.run(apply: true)
    try w.coordinator.rejectCandidate(
      recording: record.id, slot: "S1", person: w.anna.id, layoutHash: record.layout)
    var links = try w.links(record.id)
    XCTAssertNil(links["S1"]?.suggested)
    XCTAssertEqual(links["S1"]?.rejected.map(\.name), ["Anna"])
    _ = try w.run(apply: true)
    links = try w.links(record.id)
    XCTAssertNil(links["S1"]?.suggested)
  }

  func testAnAppliedRowIsShownAsANameAndNotHeIsAnswerableByItsRun() throws {
    let w = try world()
    let record = try w.record()
    XCTAssertEqual(try w.run(apply: true, mode: .applied), 2)
    let links = try w.links(record.id)
    XCTAssertNil(links["S1"]?.suggested)
    XCTAssertEqual(links["S1"]?.applied?.name, "Anna")
    XCTAssertEqual(
      SpeakerLinkResolver.profileNames(links: links, typed: [:]), ["S1": "Anna", "S2": "Boris"])
    try w.coordinator.rejectCandidate(
      recording: record.id, slot: "S1", person: w.anna.id, layoutHash: record.layout,
      suggestion: .init(
        runID: try XCTUnwrap(links["S1"]?.appliedRunID), modelID: VoiceProfileModel.id))
    XCTAssertEqual(try w.rows(record.id), ["S1:manual_reject:-:Anna", "S2:auto:applied:Boris"])
    XCTAssertNil(try w.links(record.id)["S1"]?.applied)
  }

  func testSwitchingTheModeKeepsOldRowsUntilTheNextRunWritesThemInTheCurrentMode() throws {
    let w = try world()
    let record = try w.record()
    XCTAssertEqual(try w.run(apply: true, mode: .suggested), 2)
    XCTAssertEqual(try w.run(apply: true, mode: .suggested), 0)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna", "S2:auto:suggested:Boris"])
    XCTAssertEqual(try w.run(apply: true, mode: .applied), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:applied:Anna", "S2:auto:applied:Boris"])
    XCTAssertEqual(try w.run(apply: true, mode: .applied), 0)
    XCTAssertEqual(try w.run(apply: true, mode: .suggested), 2)
  }

  func testThePeopleServiceWritesTheModeOfTheSetting() throws {
    let folder = try Fixtures.temporaryFolder()
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    let service = PeopleService.make(
      folder, try RecordingStore(url: folder.appendingPathComponent("recordings.sqlite3")),
      InMemoryVoiceKeyProvider())
    XCTAssertEqual(service.autoMode, .suggested)
    service.automaticNaming.withLock { $0 = true }
    XCTAssertEqual(service.autoMode, .applied)
  }

  func testAMicrophoneSlotIsMatchedOnTheMicrophoneFileAndMeAndTheSystemSlotAreNot() throws {
    let w = try world()
    let record = try w.meeting()
    XCTAssertEqual(try w.run(apply: true), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna", "mic-1:auto:suggested:Boris"])
  }

  func testAMicrophoneSlotOfARecordWithoutTheMicrophoneFileIsLeftAlone() throws {
    let w = try world()
    let record = try w.meeting(withMicrophoneFile: false)
    XCTAssertEqual(try w.run(apply: true), 1)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna"])
  }

  func testTheOwnerBecomesMeOnTheMicrophoneAndIsNeverSuggestedOrTakenOnTheSystemTrack() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let name = "\(UUID().uuidString).wav"
    try Fixtures.writeWAV(
      Fixtures.voice(0.2, seconds: 12), to: w.audio.appendingPathComponent(name))
    var transcript = FileTranscript(source: "test", duration: 12)
    transcript.complete = true
    transcript.audioFile = name
    transcript.ownVoiceAudioFile = name
    transcript.segments = [
      TranscriptSegment(start: 0, end: 12, text: "echo", speakerID: "S2", channel: "system"),
      TranscriptSegment(start: 0, end: 12, text: "mic", speakerID: "mic-1", channel: "microphone"),
    ]
    let id = try w.history.create(transcript, category: .meeting)
    XCTAssertEqual(try w.run(apply: true), 1)
    XCTAssertEqual(try w.rows(id), [])
    XCTAssertEqual(try w.speakers(id), ["S2", "me"])
  }

  func testAnOldMeetingGetsMeForItsMicrophoneSlotAndTheTextAndTimesStay() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let record = try w.meeting(withOwnerSlot: false)
    let before = try XCTUnwrap(try w.history.load(record.id)).segments
    let plan = try w.plan()
    XCTAssertEqual(plan.changes, 2)
    XCTAssertEqual(try w.apply(plan), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna"])
    let after = try XCTUnwrap(try w.history.load(record.id)).segments
    XCTAssertEqual(after.map(\.speakerID), ["S1", "me"])
    XCTAssertEqual(after.map(\.text), before.map(\.text))
    XCTAssertEqual(after.map(\.start), before.map(\.start))
    XCTAssertEqual(try w.run(apply: true), 0)
  }

  func testAChangeOfAnotherSlotAfterTheClaimStopsTheNextStepsOfThePlan() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let record = try w.meeting(withOwnerSlot: false)
    let plan = try w.plan()
    XCTAssertEqual(plan.changes, 2)
    let history = w.history
    let id = record.id
    let written = try w.apply(
      plan,
      afterClaim: { _ in
        guard var changed = try? history.load(id) else { return }
        let first = changed.segments[0]
        changed.segments[0] = TranscriptSegment(
          start: first.start, end: 11, text: first.text, speakerID: first.speakerID,
          channel: first.channel)
        try? history.replace(id, transcript: changed)
      })
    XCTAssertEqual(written, 1, "only the claim: the result for the old layout is not written")
    XCTAssertEqual(try w.rows(id), [])
  }

  func testRenamingTheOwnerSlotKeepsTheLinksOfTheOtherSlots() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let record = try w.meeting(withOwnerSlot: false)
    try w.coordinator.assignManual(
      recording: record.id, slot: "S1", person: w.anna.id, layoutHash: record.layout)
    XCTAssertEqual(try w.run(apply: true), 1)
    XCTAssertEqual(try w.speakers(record.id), ["S1", "me"])
    let links = try w.links(record.id)
    XCTAssertEqual(links["S1"]?.assigned?.name, "Anna")
    XCTAssertEqual(try w.rows(record.id), ["S1:manual_assign:-:Anna"])
    let snapshot = try XCTUnwrap(try w.history.linksSnapshot(for: record.id))
    XCTAssertTrue(snapshot.rows.allSatisfy { !$0.stale && $0.layoutHash == snapshot.layoutHash })
  }

  func testRenamingTheOwnerSlotKeepsAnAutomaticLinkOfAnotherSlot() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let record = try w.meeting(withOwnerSlot: false)
    try w.seedAuto(record.id, slot: "S1", person: w.anna)
    XCTAssertTrue(try w.claim(record.id))
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna"])
    XCTAssertEqual(try w.links(record.id)["S1"]?.suggested?.name, "Anna")
  }

  func testAClaimFromAPlanRenamesOnlyThePlannedSlotOnThePlannedRecord() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let name = "\(UUID().uuidString).wav"
    try Fixtures.writeWAV(
      Fixtures.voice(0.2, seconds: 12) + Fixtures.voice(0.1, seconds: 12),
      to: w.audio.appendingPathComponent(name))
    var transcript = FileTranscript(source: "test", duration: 24)
    transcript.complete = true
    transcript.audioFile = name
    transcript.ownVoiceAudioFile = name
    transcript.segments = [
      TranscriptSegment(start: 0, end: 12, text: "a", speakerID: "mic-1", channel: "microphone"),
      TranscriptSegment(start: 12, end: 24, text: "b", speakerID: "mic-2", channel: "microphone"),
    ]
    let id = try w.history.create(transcript, category: .meeting)
    let layout = try XCTUnwrap(try w.history.layoutHash(for: id))
    let claim = DictationOwnerClaim(
      history: w.history, audioDirectory: w.audio,
      owner: OwnerVoiceReference(
        vectors: [[0, 1, 0, 0]], makeVoice: { SpeakerTurnVoice(analyzer: Fixtures.analyzer()) }))
    func expected(_ slot: String, layout: String, ownVoice: String?) -> DictationOwnerClaim.Expected
    {
      .init(slot: slot, layoutHash: layout, audioFile: name, ownVoiceAudioFile: ownVoice)
    }
    XCTAssertFalse(try claim.run(id, expected: expected("mic-2", layout: layout, ownVoice: name)))
    XCTAssertFalse(
      try claim.run(id, expected: expected("mic-1", layout: layout, ownVoice: "other.wav")))
    XCTAssertFalse(try claim.run(id, expected: expected("mic-1", layout: "old", ownVoice: name)))
    XCTAssertEqual(try w.speakers(id), ["mic-1", "mic-2"])
    XCTAssertTrue(try claim.run(id, expected: expected("mic-1", layout: layout, ownVoice: name)))
    XCTAssertEqual(try w.speakers(id), ["me", "mic-2"])
  }

  func testTheOwnerIsNotSuggestedForAFileOrASystemSlot() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let name = "\(UUID().uuidString).wav"
    try Fixtures.writeWAV(
      Fixtures.voice(0.2, seconds: 12), to: w.audio.appendingPathComponent(name))
    func record(_ channel: String?, _ slot: String, _ category: RecordingCategory) throws -> UUID {
      var transcript = FileTranscript(source: "test", duration: 12)
      transcript.complete = true
      transcript.audioFile = name
      transcript.segments = [
        TranscriptSegment(start: 0, end: 12, text: "x", speakerID: slot, channel: channel)
      ]
      return try w.history.create(transcript, category: category)
    }
    let file = try record(nil, "1", .file)
    let meeting = try record("system", "S2", .meeting)
    XCTAssertEqual(try w.run(apply: true), 0)
    XCTAssertEqual(try w.rows(file), [])
    XCTAssertEqual(try w.rows(meeting), [])
    XCTAssertEqual(try w.speakers(file), ["1"])
    XCTAssertEqual(try w.speakers(meeting), ["S2"])
  }

  func testAllPathsNameTheSameOwnerOnADictationAndOnAMicrophoneCluster() throws {
    func pair(_ w: World) throws -> (dictation: UUID, meeting: UUID) {
      let name = "\(UUID().uuidString).wav"
      try Fixtures.writeWAV(
        Fixtures.voice(0.2, seconds: 12) + Fixtures.voice(0.1, seconds: 12),
        to: w.audio.appendingPathComponent(name))
      var transcript = FileTranscript(source: "test", duration: 24)
      transcript.complete = true
      let main = "\(UUID().uuidString).wav"
      try Fixtures.writeWAV(
        Fixtures.voice(0.1, seconds: 12), to: w.audio.appendingPathComponent(main))
      transcript.audioFile = main
      transcript.ownVoiceAudioFile = name
      transcript.segments = [
        TranscriptSegment(start: 0, end: 12, text: "far", speakerID: "S1", channel: "system"),
        TranscriptSegment(start: 0, end: 12, text: "a", speakerID: "mic-1", channel: "microphone"),
        TranscriptSegment(start: 12, end: 24, text: "b", speakerID: "mic-2", channel: "microphone"),
      ]
      let meeting = try w.history.create(transcript, category: .meeting)
      return (try w.dictation(level: 0.2), meeting)
    }
    func named(_ w: World, _ ids: (dictation: UUID, meeting: UUID)) throws -> [String: [String?]] {
      ["dictation": try w.speakers(ids.dictation), "meeting": try w.speakers(ids.meeting)]
    }
    let expected: [String: [String?]] = [
      "dictation": ["me", "me"], "meeting": ["S1", "me", "mic-2"],
    ]
    let live = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let owner = OwnerVoiceReference(
      vectors: [[0, 1, 0, 0]],
      makeVoice: { SpeakerTurnVoice(analyzer: Fixtures.analyzer()) })
    let liveIDs = try pair(live)
    let loaded = try XCTUnwrap(try live.history.load(liveIDs.meeting))
    let mic = loaded.segments.filter { $0.channel == "microphone" }
    let samples = try HistoryReidentification.readSamples(
      try XCTUnwrap(
        HistoryReidentification.audioURL(loaded.ownVoiceAudioFile, in: live.audio)))
    let voice = try owner.makeVoice()
    let similarity = try MicrophoneSpeakers.ownerSimilarity(
      segments: mic, matcher: try owner.matcher()
    ) { parts in
      let first = Int(parts[0].start * 16_000)
      let last = Int(parts[parts.count - 1].end * 16_000)
      return try voice.vector(
        samples: Array(samples[first..<last]), start: 0, end: Double(last - first) / 16_000)
    }
    let names = MicrophoneSpeakers.names(
      of: mic, ownerSimilarity: similarity, hasOwnerSample: true)
    XCTAssertEqual(names["mic-1"], "me")
    XCTAssertNotEqual(names["mic-2"], "me")
    let claimed = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let claimedIDs = try pair(claimed)
    XCTAssertTrue(try claimed.claim(claimedIDs.dictation))
    XCTAssertTrue(try claimed.claim(claimedIDs.meeting))
    let resigned = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let resignedIDs = try pair(resigned)
    XCTAssertEqual(try resigned.run(apply: true), 4)
    for (world, ids) in [(claimed, claimedIDs), (resigned, resignedIDs)] {
      let result = try named(world, ids)
      XCTAssertEqual(result["dictation"] ?? [], expected["dictation"] ?? [])
      XCTAssertEqual(result["meeting"] ?? [], expected["meeting"] ?? [])
    }
  }

  func testAPlanForAMicrophoneSlotIsRefusedWhenTheMicrophoneFileChanged() throws {
    let w = try world()
    let record = try w.meeting()
    let plan = try w.plan()
    XCTAssertEqual(plan.changes, 2)
    try w.history.setOwnVoiceAudioReference(id: record.id, name: "another-\(UUID().uuidString).wav")
    XCTAssertThrowsError(try w.apply(plan)) {
      XCTAssertEqual($0 as? HistoryReidentification.Failure, .inputChanged)
    }
    XCTAssertEqual(try w.rows(record.id), [])
  }

  func testAResultMeasuredOnAMicrophoneFileThatChangedMeanwhileIsNotWritten() throws {
    let w = try world()
    let record = try w.meeting()
    let history = w.history
    let id = record.id
    let changed = Mutex(false)
    let changes = try w.run(
      apply: true,
      whileEmbedding: {
        if changed.withLock({ done -> Bool in
          defer { done = true }
          return !done
        }) {
          try? history.setOwnVoiceAudioReference(id: id, name: "another-\(UUID().uuidString).wav")
        }
      })
    XCTAssertTrue(changed.withLock { $0 })
    XCTAssertEqual(
      changes, 0,
      "every slot of the record was refused: the microphone file is not the one measured")
    XCTAssertEqual(try w.rows(id), [])
  }

  func testADictationWithTheOwnerVoiceGetsMeAndOneWithAnotherVoiceStaysAndGetsTheOtherPerson()
    throws
  {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let mine = try w.dictation(level: 0.2)
    XCTAssertTrue(try w.claim(mine))
    XCTAssertEqual(try w.speakers(mine), ["me", "me"])
    let other = try w.dictation(level: 0.1)
    XCTAssertFalse(try w.claim(other))
    XCTAssertEqual(try w.speakers(other), ["1", "1"])
    XCTAssertEqual(try w.run(apply: true, recordings: [other]), 1)
    XCTAssertEqual(try w.rows(other), ["1:auto:suggested:Anna"])
  }

  func testAManualChoiceBeforeTheClaimKeepsTheSlotAndTheChoice() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let id = try w.dictation(level: 0.2)
    let layout = try XCTUnwrap(try w.history.layoutHash(for: id))
    try w.coordinator.assignManual(
      recording: id, slot: "1", person: w.anna.id, layoutHash: layout)
    XCTAssertFalse(try w.claim(id))
    XCTAssertEqual(try w.speakers(id), ["1", "1"])
    XCTAssertEqual(try w.rows(id), ["1:manual_assign:-:Anna"])
  }

  func testAManualChoiceDuringTheAnalysisKeepsTheSlotAndTheChoice() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let id = try w.dictation(level: 0.2)
    let layout = try XCTUnwrap(try w.history.layoutHash(for: id))
    let coordinator = w.coordinator
    let anna = w.anna.id
    let chosen = Mutex(false)
    let claimed = try w.claim(
      id,
      whileEmbedding: {
        if chosen.withLock({ done -> Bool in
          defer { done = true }
          return !done
        }) {
          try? coordinator.rejectCandidate(
            recording: id, slot: "1", person: anna, layoutHash: layout)
        }
      })
    XCTAssertTrue(chosen.withLock { $0 })
    XCTAssertFalse(claimed)
    XCTAssertEqual(try w.speakers(id), ["1", "1"])
    XCTAssertEqual(try w.rows(id), ["1:manual_reject:-:Anna"])
  }

  func testADictationWithoutAnOwnerSampleIsMeBecauseItIsTheOnlyVoice() throws {
    let w = try world()
    let id = try w.dictation(level: 0.2)
    XCTAssertTrue(try w.claim(id, ownerVector: nil))
    XCTAssertEqual(try w.speakers(id), ["me", "me"])
  }

  func testTheLoneVoiceRuleRunsInTheBackgroundQueueWithoutAnyProfile() throws {
    let w = try World(modelID: modelID, profileModelID: "another-model")
    let id = try w.dictation(level: 0.2)
    struct Empty: HistoryRematching, OwnerVoiceClaiming, @unchecked Sendable {
      let w: World
      func canRematch() throws -> Bool { false }
      func claimOwner(in recording: UUID) throws -> Bool {
        try w.claim(recording, ownerVector: nil)
      }
      func rematch(
        apply: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void
      ) throws -> Int { 0 }
    }
    let changed = Mutex(0)
    let matching = NewRecordingMatching(
      service: Empty(w: w), owner: Empty(w: w), changed: { changed.withLock { $0 += 1 } })
    let finished = expectation(description: "done")
    matching.schedule(id, dictation: true, done: { finished.fulfill() })
    wait(for: [finished], timeout: 30)
    XCTAssertEqual(try w.speakers(id), ["me", "me"])
    XCTAssertEqual(changed.withLock { $0 }, 1)
  }

  func testTheRematchPassStillClaimsTheLoneVoiceWithoutAnyProfile() throws {
    let w = try World(modelID: modelID, profileModelID: "another-model")
    let id = try w.dictation(level: 0.2)
    XCTAssertEqual(try w.run(apply: true), 1)
    XCTAssertEqual(try w.speakers(id), ["me", "me"])
  }

  func testADictationThatDoesNotMatchTheOwnerSampleKeepsItsSlotEvenWhenAlone() throws {
    let w = try world()
    let id = try w.dictation(level: 0.1)
    XCTAssertFalse(try w.claim(id, ownerVector: [0, 1, 0, 0]))
    XCTAssertEqual(try w.speakers(id), ["1", "1"])
  }

  private struct Live: HistoryRematching, OwnerVoiceClaiming, @unchecked Sendable {
    let w: World
    func canRematch() throws -> Bool { true }
    func claimOwner(in recording: UUID) throws -> Bool { try w.claim(recording) }
    func rematch(
      apply: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
      progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> Int { try w.run(apply: apply, recordings: recordings) }
  }

  func testTheTwoStepsRunAgainAfterTheTextOfADictationWasReplaced() throws {
    let w = try World(modelID: modelID, profileModelID: modelID, borisIsSelf: true)
    let id = try w.dictation(level: 0.2)
    let matching = NewRecordingMatching(service: Live(w: w), owner: Live(w: w))
    func schedule() {
      let finished = expectation(description: "done")
      matching.schedule(id, dictation: true, done: { finished.fulfill() })
      wait(for: [finished], timeout: 30)
    }
    schedule()
    XCTAssertEqual(try w.speakers(id), ["me", "me"])
    var again = try XCTUnwrap(try w.history.load(id))
    again.segments = again.segments.map {
      TranscriptSegment(
        start: $0.start, end: $0.end, text: $0.text, speakerID: "1", channel: $0.channel)
    }
    try w.history.replace(id, transcript: again)
    XCTAssertEqual(try w.speakers(id), ["1", "1"])
    schedule()
    XCTAssertEqual(try w.speakers(id), ["me", "me"])
  }

  func testANewRecordGetsItsSuggestionsInTheBackgroundAndOthersStayUntouched() throws {
    let w = try world()
    let old = try w.record()
    let fresh = try w.record()
    struct Live: HistoryRematching, @unchecked Sendable {
      let w: World
      func canRematch() throws -> Bool { true }
      func rematch(
        apply: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int, Int) -> Void
      ) throws -> Int { try w.run(apply: apply, recordings: recordings) }
    }
    let finished = expectation(description: "done")
    NewRecordingMatching(service: Live(w: w)).schedule(fresh.id, done: { finished.fulfill() })
    wait(for: [finished], timeout: 30)
    XCTAssertEqual(try w.rows(fresh.id), ["S1:auto:suggested:Anna", "S2:auto:suggested:Boris"])
    XCTAssertEqual(try w.rows(old.id), [])
  }

  func testAResetDuringTheAnalysisIsNotUndoneByTheResultOfTheOldRun() throws {
    let w = try world()
    let record = try w.record()
    try w.seedAuto(record.id, slot: "S1", person: w.boris)
    let reset = Mutex(false)
    let history = w.history
    let id = record.id
    let layout = record.layout
    let changes = try w.run(
      apply: true,
      whileEmbedding: {
        let first = reset.withLock { done -> Bool in
          defer { done = true }
          return !done
        }
        if first {
          try? history.resetSlot(recording: id, slot: "S1", layoutHash: layout)
        }
      })
    XCTAssertTrue(reset.withLock { $0 })
    XCTAssertEqual(try w.rows(record.id).filter { $0.hasPrefix("S1:") }, [])
    XCTAssertEqual(changes, 1, "Only S2 changed; the slot that was reset is left alone")
  }

  func testADryRunWithAnUnfinishedDeletionFailsAndKeepsTheData() throws {
    let w = try world()
    _ = try w.record()
    _ = try w.history.beginPurge(scope: .all, person: nil, removeNames: false)
    XCTAssertThrowsError(try w.run(apply: false)) {
      XCTAssertEqual($0 as? HistoryReidentification.Failure, .deletionUnfinished)
    }
    XCTAssertEqual(try w.history.unfinishedPurges().count, 1)
    XCTAssertEqual(try w.coordinator.existingPeople()?.people().count, 2)
  }

  func testALayoutSavedBetweenTheReadAndTheStartOfTheRunGetsNoResultOfTheOldReplies() throws {
    let w = try world()
    let record = try w.record()
    let history = w.history
    let changes = try w.run(
      apply: true,
      afterRecordRead: { id in
        guard var transcript = try? history.load(id) else { return }
        transcript.segments[1] = TranscriptSegment(
          start: 6, end: 11, text: "two", speakerID: "S1")
        try? history.replace(id, transcript: transcript)
      })
    XCTAssertEqual(changes, 0)
    XCTAssertEqual(try w.rows(record.id), [])
  }

  func testAnAudioReferenceChangedBetweenTheReadAndTheStartOfTheRunGetsNoResult() throws {
    let w = try world()
    let record = try w.record()
    let history = w.history
    let changes = try w.run(
      apply: true,
      afterRecordRead: { id in try? history.setAudioReference(id: id, name: "other.wav") })
    XCTAssertEqual(changes, 0)
    XCTAssertEqual(try w.rows(record.id), [])
  }

  func testTheSaveWritesExactlyThePlanOfTheTrialPass() throws {
    let w = try world()
    let record = try w.record()
    let plan = try w.plan()
    XCTAssertEqual(plan.changes, 2)
    XCTAssertEqual(try w.rows(record.id), [], "The trial pass writes nothing")
    XCTAssertEqual(try w.apply(plan), 2)
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna", "S2:auto:suggested:Boris"])
  }

  func testARecordAddedAfterTheTrialPassIsNotInTheSave() throws {
    let w = try world()
    let first = try w.record()
    let plan = try w.plan()
    let later = try w.record()
    XCTAssertEqual(try w.apply(plan), 2)
    XCTAssertEqual(try w.rows(first.id).count, 2)
    XCTAssertEqual(try w.rows(later.id), [], "Only what the user was shown is written")
  }

  func testARecordSavedAgainAfterTheTrialPassRefusesTheWholeSave() throws {
    let w = try world()
    let first = try w.record()
    let second = try w.record()
    let plan = try w.plan()
    var changed = try XCTUnwrap(try w.history.load(second.id))
    changed.segments[1] = TranscriptSegment(start: 6, end: 11, text: "two", speakerID: "S1")
    try w.history.replace(second.id, transcript: changed)
    XCTAssertThrowsError(try w.apply(plan)) {
      XCTAssertEqual($0 as? HistoryReidentification.Failure, .inputChanged)
    }
    XCTAssertEqual(try w.rows(first.id), [], "Nothing is written when one record differs")
  }

  func testAChangedSampleSetAfterTheTrialPassRefusesTheSave() throws {
    let w = try world()
    let record = try w.record()
    let plan = try w.plan()
    try w.coordinator.people().addSample(
      person: w.anna.id, modelID: modelID, vector: [1, 0, 0, 0], netSpeechSeconds: 12,
      source: .fileRange,
      consent: ConsentStatement(
        statementVersion: "1", locale: "en", subject: .otherAttested, scope: "test"))
    XCTAssertThrowsError(try w.apply(plan)) {
      XCTAssertEqual($0 as? HistoryReidentification.Failure, .inputChanged)
    }
    XCTAssertEqual(try w.rows(record.id), [])
  }

  func testAnAudioReferenceChangedAfterTheTrialPassRefusesTheSave() throws {
    let w = try world()
    let record = try w.record()
    let plan = try w.plan()
    try w.history.setAudioReference(id: record.id, name: "other.wav")
    XCTAssertThrowsError(try w.apply(plan)) {
      XCTAssertEqual($0 as? HistoryReidentification.Failure, .inputChanged)
    }
    XCTAssertEqual(try w.rows(record.id), [])
  }

  func testACancelDuringTheAnalysisWritesNothingMoreForThatSlot() throws {
    let w = try world()
    let record = try w.record()
    let cancelled = Mutex(false)
    XCTAssertThrowsError(
      try w.run(
        apply: true, whileEmbedding: { cancelled.withLock { $0 = true } },
        isCancelled: { cancelled.withLock { $0 } })
    ) { XCTAssertEqual($0 as? HistoryReidentification.Cancelled, .init(written: 0)) }
    XCTAssertEqual(try w.rows(record.id), [])
  }

  func testACancelAfterTheLastWriteIsReportedNotAsDone() throws {
    let w = try world()
    let record = try w.record()
    let history = w.history
    let id = record.id
    XCTAssertThrowsError(
      try w.run(
        apply: true,
        isCancelled: {
          ((try? history.assignments(for: id)) ?? []).contains { $0.speakerSlot == "S2" }
        })
    ) { XCTAssertEqual($0 as? HistoryReidentification.Cancelled, .init(written: 2)) }
    XCTAssertEqual(try w.rows(record.id).count, 2)
  }

  func testACancelDuringTheSaveOfAPlanKeepsWhatWasWrittenAndCountsIt() throws {
    let w = try world()
    let record = try w.record()
    let plan = try w.plan()
    let history = w.history
    let id = record.id
    XCTAssertThrowsError(
      try w.apply(
        plan,
        isCancelled: {
          ((try? history.assignments(for: id)) ?? []).contains { $0.speakerSlot == "S1" }
        })
    ) { XCTAssertEqual($0 as? HistoryReidentification.Cancelled, .init(written: 1)) }
    XCTAssertEqual(try w.rows(record.id), ["S1:auto:suggested:Anna"])
  }

  func testARecordWhoseAudioVanishesAfterTheCheckIsSkippedAndTheOthersAreDone() throws {
    let w = try world()
    let broken = try w.record()
    let fine = try w.record()
    let audio = w.audio
    let history = w.history
    let changes = try w.run(
      apply: true,
      afterRecordRead: { id in
        guard id == broken.id, let name = try? history.load(id)?.audioFile else { return }
        try? FileManager.default.removeItem(at: audio.appendingPathComponent(name))
      })
    XCTAssertEqual(changes, 2)
    XCTAssertEqual(try w.rows(broken.id), [])
    XCTAssertEqual(try w.rows(fine.id).count, 2)
  }

  func testARecordDeletedAfterTheReadIsSkippedAndTheOthersAreDone() throws {
    let w = try world()
    let gone = try w.record()
    let fine = try w.record()
    let history = w.history
    let changes = try w.run(
      apply: true, afterRecordRead: { id in if id == gone.id { try? history.delete(id) } })
    XCTAssertEqual(changes, 2)
    XCTAssertEqual(try w.rows(fine.id).count, 2)
  }

  func testAnAudioFileThatCannotBeReadSkipsItsRecordAndTheOthersAreDone() throws {
    let w = try world()
    let broken = try w.record()
    let fine = try w.record()
    let name = try XCTUnwrap(try w.history.load(broken.id)?.audioFile)
    try Data("not audio".utf8).write(to: w.audio.appendingPathComponent(name))
    XCTAssertEqual(try w.run(apply: true), 2)
    XCTAssertEqual(try w.rows(broken.id), [])
    XCTAssertEqual(try w.rows(fine.id).count, 2)
  }
}
