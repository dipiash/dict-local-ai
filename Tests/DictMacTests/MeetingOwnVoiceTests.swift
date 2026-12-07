import CoreAudio
import DictApplication
import DictCore
import Synchronization
import XCTest

@testable import DictLocalAI

private final class WordPipeline: MeetingRecognizingPipeline, Sendable {
  private struct State {
    var buffer = MeetingAudioBuffer()
    var received: [Float] = []
    var queued: [([TranscriptSegment], Double)] = []
    var all: [TranscriptSegment] = []
  }
  private let state = Mutex(State())
  private let speaker: String?
  private let channel: String
  private let live: Bool
  private let failOnFinish: Bool
  private let breakWith: Error?
  private let onFailure: (@MainActor @Sendable (Error) -> Void)?
  private let reshape: (@Sendable ([TranscriptSegment]) -> [TranscriptSegment])?
  private let onUpdate: @MainActor @Sendable ([TranscriptSegment], Double) -> Void
  private let onFinalize: (@MainActor @Sendable ([TranscriptSegment], DiarizationAudit) -> Void)?
  struct Diarized: Sendable {
    let cluster: @Sendable (TranscriptSegment) -> String
    let ownerSimilarity: [String: Double]
    let onFinal: @MainActor @Sendable (MicrophoneSpeakers.Final) -> Void
  }
  private let diarized: Diarized?

  init(
    speaker: String?, channel: String, live: Bool = false, failOnFinish: Bool = false,
    breakWith: Error? = nil, onFailure: (@MainActor @Sendable (Error) -> Void)? = nil,
    reshape: (@Sendable ([TranscriptSegment]) -> [TranscriptSegment])? = nil,
    diarized: Diarized? = nil,
    onUpdate: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void,
    onFinalize: (@MainActor @Sendable ([TranscriptSegment], DiarizationAudit) -> Void)?
  ) {
    self.diarized = diarized
    self.speaker = speaker
    self.channel = channel
    self.live = live
    self.failOnFinish = failOnFinish
    self.breakWith = breakWith
    self.onFailure = onFailure
    self.reshape = reshape
    self.onUpdate = onUpdate
    self.onFinalize = onFinalize
  }

  var received: [Float] { state.withLock { $0.received } }

  func append(samples: [Float], at start: Double) -> Bool {
    state.withLock { value in
      value.received += samples
      guard (try? value.buffer.append(samples, at: start)) != nil else { return false }
      if live { queue(&value, final: false) }
      return true
    }
  }

  private func queue(_ value: inout State, final: Bool) {
    while let batch = value.buffer.take(final: final) {
      let rate = Double(AudioWindow.sampleRate)
      let local = batch.window.keep.lowerBound - batch.window.read.lowerBound
      let keep = batch.samples[local..<(local + batch.window.keep.count)]
      let signature = Int(keep.reduce(Float(0)) { $0 + abs($1) } * 1_000) % 99_991
      let start = batch.offset + Double(batch.window.keep.lowerBound) / rate
      let end = batch.offset + Double(batch.window.keep.upperBound) / rate
      let segment = TranscriptSegment(
        start: start, end: end, text: "word\(signature)", speakerID: speaker, channel: channel)
      value.queued.append(([segment], end))
      value.all.append(segment)
    }
  }

  @MainActor func deliverLive() {
    let ready = state.withLock { value -> [([TranscriptSegment], Double)] in
      defer { value.queued = [] }
      return value.queued
    }
    for (segments, until) in ready { onUpdate(segments, until) }
  }

  func finish(completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void) {
    let (updates, all) = state.withLock {
      value -> ([([TranscriptSegment], Double)], [TranscriptSegment]) in
      queue(&value, final: true)
      defer { value.queued = [] }
      return (value.queued, value.all)
    }
    let failing = failOnFinish
    let broken = breakWith
    let final = reshape?(all) ?? all
    Task { @MainActor in
      for (segments, until) in updates { onUpdate(segments, until) }
      if let broken {
        onFailure?(broken)
        completion(.failure(broken))
        return
      }
      if failing {
        completion(.failure(AppFailure("meeting.recognition-interrupted")))
        return
      }
      if let diarized {
        let raw = all.map {
          TranscriptSegment(
            start: $0.start, end: $0.end, text: $0.text, speakerID: diarized.cluster($0),
            channel: $0.channel,
            words: [TimedWord(text: " " + $0.text, start: $0.start, end: $0.end)])
        }
        diarized.onFinal(
          .init(
            segments: raw, ownerSimilarity: diarized.ownerSimilarity,
            hasOwnerSample: !diarized.ownerSimilarity.isEmpty))
      }
      if let onFinalize {
        let audit = DiarizationAudit(
          source: "test", duration: 0, method: "test", words: [], rawTurns: [])
        onFinalize(final, audit)
      }
      completion(.success(()))
    }
  }

  func cancel() {}
}

@MainActor
private final class Outcome {
  var live: [TranscriptSegment] = []
  var final: [TranscriptSegment]?
  var partial: [TranscriptSegment]?
  var systemPipeline: WordPipeline?
  var ownVoicePipeline: WordPipeline?
  var ownVoiceRequests = 0
  var microphoneFailures = 0
}

final class MeetingOwnVoiceTests: IsolatedTestCase {
  private let rate = AudioWindow.sampleRate

  private func noise(_ count: Int, seed: UInt64) -> [Float] {
    var state = seed
    return (0..<count).map { _ -> Float in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Float(Int64(bitPattern: state >> 11) % 1_800_000) / 2_000_000
    }
  }

  @MainActor
  private func makeTracks(
    _ outcome: Outcome, withOwnVoice: Bool, live: Bool = false, failSystemFinish: Bool = false,
    microphone: (cluster: @Sendable (TranscriptSegment) -> String, owner: [String: Double])? = nil,
    microphoneError: Error? = nil,
    reshape: (@Sendable ([TranscriptSegment]) -> [TranscriptSegment])? = nil
  ) async throws -> MeetingTracks {
    let setup: (cluster: @Sendable (TranscriptSegment) -> String, owner: [String: Double]) =
      microphone ?? ({ _ in "1" }, [:])
    return try await MeetingTracks.make(
      makeSystem: { update, _, finalize in
        let pipeline = WordPipeline(
          speaker: "1", channel: "system", live: live, failOnFinish: failSystemFinish,
          reshape: reshape, onUpdate: update, onFinalize: finalize)
        outcome.systemPipeline = pipeline
        return pipeline
      },
      makeOwnVoice: withOwnVoice
        ? { update, failure, finalize in
          outcome.ownVoiceRequests += 1
          let pipeline = WordPipeline(
            speaker: OwnVoice.provisionalID, channel: OwnVoice.channel, live: live,
            breakWith: microphoneError, onFailure: failure,
            diarized: .init(
              cluster: setup.cluster, ownerSimilarity: setup.owner, onFinal: finalize),
            onUpdate: update, onFinalize: nil)
          outcome.ownVoicePipeline = pipeline
          return pipeline
        } : nil,
      onUpdate: { segments, _ in outcome.live += segments },
      onFailure: { _ in XCTFail("The pipeline failed") },
      onFinalize: { segments, _ in outcome.final = segments },
      onOwnVoiceFailure: { _ in outcome.microphoneFailures += 1 },
      onPartial: { outcome.partial = $0 })
  }

  private func folder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func record(_ samples: [Float], tap: Int, pipeline: WordPipeline) throws -> URL {
    let directory = folder()
    let audio = try HistoryAudioFile(kind: .meeting, directory: directory)
    let route = MeetingAudioRoute(pipeline: pipeline, audio: audio)
    var position = 0
    while position < samples.count {
      let end = min(position + tap, samples.count)
      route.receive(Array(samples[position..<end]), at: Double(position) / Double(rate))
      position = end
    }
    XCTAssertTrue(audio.finalizeSynchronously())
    return directory.appendingPathComponent(audio.name)
  }

  private func tracks() -> (system: [Float], own: [Float]) {
    let system = noise(40 * rate, seed: 11)
    let own = Array(system.prefix(16 * rate)) + noise(24 * rate, seed: 12)
    return (system, own)
  }

  @MainActor
  func testWithoutTheMicrophoneTheFinalSegmentsAreTheSystemOnes() async throws {
    let outcome = Outcome()
    let tracks = try await makeTracks(outcome, withOwnVoice: false)
    XCTAssertNil(tracks.ownVoice)
    XCTAssertEqual(outcome.ownVoiceRequests, 0)
    let route = MeetingAudioRoute(pipeline: tracks.system, audio: nil)
    route.receive(noise(20 * rate, seed: 3), at: 0)
    await finish(tracks)
    let final = try XCTUnwrap(outcome.final)
    XCTAssertFalse(final.isEmpty)
    XCTAssertEqual(final.map(\.speakerID), final.map { _ in "1" })
    XCTAssertEqual(final, outcome.live)
  }

  @MainActor
  func testEchoIsLeftOutOwnSpeechStaysAndFinishDoesNotEraseIt() async throws {
    let outcome = Outcome()
    let tracks = try await makeTracks(outcome, withOwnVoice: true)
    let audio = self.tracks()
    let systemRoute = MeetingAudioRoute(pipeline: tracks.system, audio: nil)
    let ownRoute = MeetingAudioRoute(pipeline: try XCTUnwrap(tracks.ownVoice), audio: nil)
    systemRoute.receive(audio.system, at: 0)
    ownRoute.receive(audio.own, at: 0)
    await finish(tracks)
    let final = try XCTUnwrap(outcome.final)
    let mine = final.filter { $0.speakerID == OwnVoice.speakerID }
    XCTAssertFalse(mine.isEmpty)
    XCTAssertTrue(mine.allSatisfy { $0.start >= 16 && $0.channel == OwnVoice.channel })
    XCTAssertEqual(final.filter { $0.speakerID == "1" }.count, 5)
    for shown in outcome.live where shown.speakerID == OwnVoice.speakerID {
      XCTAssertTrue(final.contains(shown))
    }
    XCTAssertEqual(final.map(\.start), final.map(\.start).sorted())
  }

  @MainActor
  func testAppAndCliGiveTheSameSegmentsOnTwoFiles() async throws {
    let audio = self.tracks()
    let app = Outcome()
    let appTracks = try await makeTracks(app, withOwnVoice: true)
    let systemFile = try record(
      audio.system, tap: 441, pipeline: try XCTUnwrap(app.systemPipeline))
    let ownFile = try record(
      audio.own, tap: 1_024, pipeline: try XCTUnwrap(app.ownVoicePipeline))
    await finish(appTracks)

    let cli = Outcome()
    let cliTracks = try await makeTracks(cli, withOwnVoice: true)
    let replay = try await MeetingFileReplay.run(
      system: systemFile, ownVoice: ownFile, tracks: cliTracks)
    guard case .success = replay.result else { return XCTFail("The replay failed") }

    let appSegments = try XCTUnwrap(app.final)
    let cliSegments = try XCTUnwrap(cli.final)
    XCTAssertTrue(appSegments.contains { $0.speakerID == OwnVoice.speakerID })
    XCTAssertEqual(cliSegments, appSegments)
    XCTAssertEqual(
      try XCTUnwrap(cli.ownVoicePipeline).received.map(\.bitPattern),
      try XCTUnwrap(app.ownVoicePipeline).received.map(\.bitPattern))
  }

  private let shifted: @Sendable ([TranscriptSegment]) -> [TranscriptSegment] = { segments in
    segments.map {
      TranscriptSegment(
        start: $0.start + 0.2, end: $0.end + 0.2, text: $0.text, speakerID: $0.speakerID,
        channel: $0.channel)
    }
  }

  @MainActor
  func testLiveUpdatesOfBothTracksInterleavedAndTheFinalMatchTheCli() async throws {
    let audio = self.tracks()
    let app = Outcome()
    let appTracks = try await makeTracks(app, withOwnVoice: true, live: true, reshape: shifted)
    let systemPipeline = try XCTUnwrap(app.systemPipeline)
    let ownPipeline = try XCTUnwrap(app.ownVoicePipeline)
    let systemDirectory = folder()
    let ownDirectory = folder()
    let systemFile = try HistoryAudioFile(kind: .meeting, directory: systemDirectory)
    let ownFile = try HistoryAudioFile(kind: .meeting, directory: ownDirectory)
    let systemRoute = MeetingAudioRoute(pipeline: systemPipeline, audio: systemFile)
    let ownRoute = MeetingAudioRoute(pipeline: ownPipeline, audio: ownFile)
    var position = 0
    var showedOwnWhileRecording = false
    while position < audio.system.count {
      let end = min(position + 8_000, audio.system.count)
      let time = Double(position) / Double(rate)
      systemRoute.receive(Array(audio.system[position..<end]), at: time)
      ownRoute.receive(Array(audio.own[position..<end]), at: time)
      systemPipeline.deliverLive()
      ownPipeline.deliverLive()
      if app.live.contains(where: { $0.speakerID == OwnVoice.provisionalID }) {
        showedOwnWhileRecording = true
      }
      position = end
    }
    XCTAssertTrue(showedOwnWhileRecording)
    XCTAssertFalse(app.live.contains { $0.speakerID == OwnVoice.speakerID })
    XCTAssertNil(app.final)
    XCTAssertTrue(systemFile.finalizeSynchronously())
    XCTAssertTrue(ownFile.finalizeSynchronously())
    await finish(appTracks)

    let cli = Outcome()
    let cliTracks = try await makeTracks(cli, withOwnVoice: true, live: true, reshape: shifted)
    let replay = try await MeetingFileReplay.run(
      system: systemDirectory.appendingPathComponent(systemFile.name),
      ownVoice: ownDirectory.appendingPathComponent(ownFile.name), tracks: cliTracks)
    guard case .success = replay.result else { return XCTFail("The replay failed") }

    let appFinal = try XCTUnwrap(app.final)
    XCTAssertEqual(try XCTUnwrap(cli.final), appFinal)
    let liveSystem = app.live.filter { $0.speakerID == "1" }
    let finalSystem = appFinal.filter { $0.speakerID == "1" }
    XCTAssertNotEqual(finalSystem, liveSystem)
    XCTAssertEqual(finalSystem.map(\.start), liveSystem.map { $0.start + 0.2 })
    XCTAssertTrue(appFinal.contains { $0.speakerID == OwnVoice.speakerID })
    XCTAssertEqual(appFinal.map(\.start), appFinal.map(\.start).sorted())
  }

  @MainActor
  func testFailedSystemFinalPassStillKeepsTheOwnTailAsAPartialResult() async throws {
    let outcome = Outcome()
    let tracks = try await makeTracks(outcome, withOwnVoice: true, failSystemFinish: true)
    let systemRoute = MeetingAudioRoute(pipeline: tracks.system, audio: nil)
    let ownRoute = MeetingAudioRoute(pipeline: try XCTUnwrap(tracks.ownVoice), audio: nil)
    systemRoute.receive(noise(10 * rate, seed: 21), at: 0)
    ownRoute.receive(noise(30 * rate, seed: 22), at: 0)
    let result: Result<Void, Error> = await withCheckedContinuation { continuation in
      tracks.finish { continuation.resume(returning: $0) }
    }
    guard case .failure = result else { return XCTFail("The failure was lost") }
    XCTAssertNil(outcome.final)
    let partial = try XCTUnwrap(outcome.partial)
    let mine = partial.filter { $0.speakerID == OwnVoice.speakerID }
    XCTAssertFalse(mine.isEmpty)
    XCTAssertTrue(mine.contains { $0.start >= 10 })
    XCTAssertFalse(partial.filter { $0.speakerID == "1" }.isEmpty)
    XCTAssertEqual(partial.map(\.start), partial.map(\.start).sorted())
  }

  @MainActor
  func testFailedSystemFinalPassWithoutTheMicrophoneGivesNoPartialResult() async throws {
    let outcome = Outcome()
    let tracks = try await makeTracks(outcome, withOwnVoice: false, failSystemFinish: true)
    MeetingAudioRoute(pipeline: tracks.system, audio: nil).receive(noise(10 * rate, seed: 5), at: 0)
    let result: Result<Void, Error> = await withCheckedContinuation { continuation in
      tracks.finish { continuation.resume(returning: $0) }
    }
    guard case .failure = result else { return XCTFail("The failure was lost") }
    XCTAssertNil(outcome.partial)
  }

  @MainActor
  func testLostMicrophoneSpanStaysAsSilenceAndLaterSpeechKeepsItsTime() async throws {
    let outcome = Outcome()
    _ = try await makeTracks(outcome, withOwnVoice: true)
    let pipeline = try XCTUnwrap(outcome.ownVoicePipeline)
    let directory = folder()
    let audio = try HistoryAudioFile(kind: .meeting, directory: directory)
    let route = MeetingAudioRoute(pipeline: pipeline, audio: audio)
    let chunk = 8_000
    let lost = 1_280
    let starts = [0, chunk + lost, 2 * chunk + lost]
    for (index, start) in starts.enumerated() {
      route.receive(
        [Float](repeating: Float(index + 1) / 10, count: chunk), at: Double(start) / Double(rate))
    }
    XCTAssertTrue(audio.finalizeSynchronously())
    let reader = try AudioFileReader(url: directory.appendingPathComponent(audio.name))
    XCTAssertEqual(reader.sampleCount, 3 * chunk + lost)
    let stored = try reader.read(0..<reader.sampleCount, session: RecognitionSession())
    XCTAssertEqual(stored[chunk - 1], 0.1, accuracy: 0.001)
    XCTAssertEqual(stored[chunk + lost / 2], 0, accuracy: 0.001)
    XCTAssertEqual(stored[chunk + lost], 0.2, accuracy: 0.001)
    XCTAssertEqual(stored[2 * chunk + lost], 0.3, accuracy: 0.001)
  }

  @MainActor
  func testOwnVoiceFileHoldsWhatItsPipelineHeard() async throws {
    let outcome = Outcome()
    _ = try await makeTracks(outcome, withOwnVoice: true)
    let pipeline = try XCTUnwrap(outcome.ownVoicePipeline)
    let url = try record(noise(5 * rate, seed: 4), tap: 700, pipeline: pipeline)
    let reader = try AudioFileReader(url: url)
    let stored = try reader.read(0..<reader.sampleCount, session: RecognitionSession())
    XCTAssertEqual(stored.map(\.bitPattern), pipeline.received.map(\.bitPattern))
  }

  @MainActor
  private func finish(_ tracks: MeetingTracks) async {
    await withCheckedContinuation { continuation in
      tracks.finish { _ in continuation.resume() }
    }
  }

  private let threeClusters: @Sendable (TranscriptSegment) -> String = {
    $0.start < 16 ? "3" : ($0.start < 28 ? "1" : "2")
  }

  @MainActor
  private func meeting(
    cluster: @escaping @Sendable (TranscriptSegment) -> String, owner: [String: Double] = [:]
  ) async throws -> [TranscriptSegment] {
    let outcome = Outcome()
    let tracks = try await makeTracks(outcome, withOwnVoice: true, microphone: (cluster, owner))
    let audio = self.tracks()
    MeetingAudioRoute(pipeline: tracks.system, audio: nil).receive(audio.system, at: 0)
    MeetingAudioRoute(pipeline: try XCTUnwrap(tracks.ownVoice), audio: nil).receive(
      audio.own, at: 0)
    await finish(tracks)
    return try XCTUnwrap(outcome.final)
  }

  private func microphone(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
    segments.filter { $0.channel == OwnVoice.channel }
  }

  @MainActor
  func testWithoutASampleSeveralVoicesBecomeSlotsAndTheEchoTakesNoSlot() async throws {
    let final = try await meeting(cluster: threeClusters)
    let mic = microphone(final)
    XCTAssertEqual(Set(mic.compactMap(\.speakerID)), ["mic-1", "mic-2"])
    XCTAssertTrue(mic.filter { $0.start < 28 }.allSatisfy { $0.speakerID == "mic-1" })
    XCTAssertTrue(mic.filter { $0.start >= 28 }.allSatisfy { $0.speakerID == "mic-2" })
    XCTAssertFalse(final.contains { $0.speakerID == OwnVoice.speakerID })
  }

  @MainActor
  func testTheClusterThatMatchesTheOwnerIsMeAndTheOtherIsASlot() async throws {
    let mic = microphone(try await meeting(cluster: threeClusters, owner: ["2": 0.9]))
    XCTAssertTrue(mic.filter { $0.start >= 28 }.allSatisfy { $0.speakerID == OwnVoice.speakerID })
    XCTAssertTrue(mic.filter { $0.start < 28 }.allSatisfy { $0.speakerID == "mic-1" })
  }

  @MainActor
  func testWhenSeveralClustersMatchOnlyTheBestIsMe() async throws {
    let mic = microphone(
      try await meeting(cluster: threeClusters, owner: ["1": 0.7, "2": 0.9]))
    XCTAssertEqual(Set(mic.filter { $0.start >= 28 }.compactMap(\.speakerID)), ["me"])
    XCTAssertEqual(Set(mic.filter { $0.start < 28 }.compactMap(\.speakerID)), ["mic-1"])
  }

  @MainActor
  func testAnEchoOnlyClusterDoesNotTakeTheOwnerLabelFromAloneOwner() async throws {
    let mic = microphone(try await meeting(cluster: { $0.start < 16 ? "3" : "1" }))
    XCTAssertFalse(mic.isEmpty)
    XCTAssertEqual(Set(mic.compactMap(\.speakerID)), ["me"])
  }

  @MainActor
  func testAppAndCliGiveTheSameSlotsOnTwoFiles() async throws {
    let audio = self.tracks()
    let microphone = (cluster: threeClusters, owner: ["2": 0.9])
    let app = Outcome()
    let appTracks = try await makeTracks(app, withOwnVoice: true, microphone: microphone)
    let systemFile = try record(
      audio.system, tap: 441, pipeline: try XCTUnwrap(app.systemPipeline))
    let ownFile = try record(
      audio.own, tap: 1_024, pipeline: try XCTUnwrap(app.ownVoicePipeline))
    await finish(appTracks)

    let cli = Outcome()
    let cliTracks = try await makeTracks(cli, withOwnVoice: true, microphone: microphone)
    let replay = try await MeetingFileReplay.run(
      system: systemFile, ownVoice: ownFile, tracks: cliTracks)
    guard case .success = replay.result else { return XCTFail("The replay failed") }

    let appSegments = try XCTUnwrap(app.final)
    XCTAssertEqual(try XCTUnwrap(cli.final), appSegments)
    XCTAssertEqual(
      Set(self.microphone(appSegments).compactMap(\.speakerID)), ["me", "mic-1"])
  }

  @MainActor
  func testALiveMeetingCutShortHoldsNoUnconfirmedMe() async throws {
    let outcome = Outcome()
    let tracks = try await makeTracks(
      outcome, withOwnVoice: true, live: true, microphone: (threeClusters, ["2": 0.9]))
    let audio = self.tracks()
    let systemRoute = MeetingAudioRoute(pipeline: tracks.system, audio: nil)
    let ownRoute = MeetingAudioRoute(pipeline: try XCTUnwrap(tracks.ownVoice), audio: nil)
    let system = try XCTUnwrap(outcome.systemPipeline)
    let own = try XCTUnwrap(outcome.ownVoicePipeline)
    var position = 0
    while position < audio.system.count {
      let end = min(position + 8_000, audio.system.count)
      let time = Double(position) / Double(rate)
      systemRoute.receive(Array(audio.system[position..<end]), at: time)
      ownRoute.receive(Array(audio.own[position..<end]), at: time)
      system.deliverLive()
      own.deliverLive()
      position = end
    }
    let shown = microphone(outcome.live)
    XCTAssertFalse(shown.isEmpty)
    XCTAssertTrue(shown.allSatisfy { $0.speakerID == OwnVoice.provisionalID })
    XCTAssertFalse(outcome.live.contains { $0.speakerID == OwnVoice.speakerID })
    XCTAssertNil(outcome.final)
    tracks.cancel()
  }

  private struct MicrophoneBroke: Error {}

  @MainActor
  func testAMicrophoneFailureKeepsTheTranscriptInTheAppAndInTheCli() async throws {
    let audio = self.tracks()
    let app = Outcome()
    let appTracks = try await makeTracks(
      app, withOwnVoice: true, microphoneError: MicrophoneBroke())
    let systemFile = try record(
      audio.system, tap: 441, pipeline: try XCTUnwrap(app.systemPipeline))
    let ownFile = try record(
      audio.own, tap: 1_024, pipeline: try XCTUnwrap(app.ownVoicePipeline))
    await finish(appTracks)
    XCTAssertEqual(app.microphoneFailures, 1)
    XCTAssertTrue(appTracks.microphoneFailure is MicrophoneBroke)
    let appFinal = try XCTUnwrap(app.final)
    XCTAssertFalse(appFinal.isEmpty)

    let cli = Outcome()
    let cliTracks = try await makeTracks(
      cli, withOwnVoice: true, microphoneError: MicrophoneBroke())
    let replay = try await MeetingFileReplay.run(
      system: systemFile, ownVoice: ownFile, tracks: cliTracks)
    let warnings = try RecognitionCommandRunner.meetingWarnings(
      result: replay.result, systemFailure: nil, hasFinal: cli.final != nil,
      microphoneFailure: cliTracks.microphoneFailure)
    XCTAssertEqual(warnings, ["microphone_failed: MicrophoneBroke"])
    XCTAssertEqual(cli.final, appFinal)
  }

  private func input(_ uid: String, _ transport: AudioOutputIdentity.Transport)
    -> MicrophoneChoice.Input
  {
    .init(uid: uid, transport: transport, device: 1)
  }

  func testBluetoothOutputWithTheDefaultMicrophoneUsesTheBuiltInOne() throws {
    let inputs = [input("headset", .bluetooth), input("mac", .builtin)]
    XCTAssertEqual(
      try MicrophoneChoice.choose(preferred: "", output: .bluetooth, inputs: inputs)?.uid, "mac")
  }

  func testOtherOutputsKeepTheDefaultMicrophone() throws {
    let inputs = [input("headset", .bluetooth), input("mac", .builtin)]
    XCTAssertNil(try MicrophoneChoice.choose(preferred: "", output: .builtin, inputs: inputs))
    XCTAssertNil(try MicrophoneChoice.choose(preferred: "", output: nil, inputs: inputs))
  }

  func testBluetoothOutputWithoutABuiltInMicrophoneOpensNoTrack() {
    let inputs = [input("headset", .bluetooth)]
    XCTAssertThrowsError(
      try MicrophoneChoice.choose(preferred: "", output: .bluetooth, inputs: inputs)
    ) { error in
      XCTAssertEqual(
        error as? MicrophoneChoice.Failure, .bluetoothOutputWithoutBuiltIn)
      XCTAssertEqual(
        MicrophoneChoice.reason(of: error), "bluetooth_output_without_built_in_microphone")
    }
    XCTAssertThrowsError(try MicrophoneChoice.choose(preferred: "", output: .bluetooth, inputs: []))
  }

  func testOtherFailuresGetTheGenericReason() {
    XCTAssertEqual(
      MicrophoneChoice.reason(of: AppFailure("audio.the-microphone-is-not-ready")), "start_failed")
  }

  func testAChosenMicrophoneWinsEvenOnBluetooth() throws {
    let inputs = [input("headset", .bluetooth), input("mac", .builtin)]
    XCTAssertEqual(
      try MicrophoneChoice.choose(preferred: "headset", output: .bluetooth, inputs: inputs)?.uid,
      "headset")
  }

  func testAMissingChosenMicrophoneFails() {
    XCTAssertThrowsError(
      try MicrophoneChoice.choose(
        preferred: "gone", output: .builtin, inputs: [input("mac", .builtin)]))
  }
}
