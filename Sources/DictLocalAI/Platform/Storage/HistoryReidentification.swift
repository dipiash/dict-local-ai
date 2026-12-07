import DictCore
import DictStorage
import Foundation

struct HistoryReidentification {
  let history: RecordingStore
  let coordinator: VoiceDataCoordinator
  let audioDirectory: URL
  let voice: SpeakerTurnVoice
  let mode: AutoMode
  var afterRecordRead: (@Sendable (UUID) -> Void)?
  var afterClaim: (@Sendable (UUID) -> Void)?

  init(
    history: RecordingStore, coordinator: VoiceDataCoordinator, audioDirectory: URL,
    voice: SpeakerTurnVoice, mode: AutoMode = .suggested
  ) {
    self.history = history
    self.coordinator = coordinator
    self.audioDirectory = audioDirectory
    self.voice = voice
    self.mode = mode
  }

  enum Failure: Error, Equatable {
    case deletionUnfinished
    case inputChanged
  }

  struct Cancelled: Error, Equatable {
    let written: Int
  }

  struct Plan: Equatable, Sendable {
    struct Item: Equatable, Sendable {
      let recording: UUID
      let slot: String
      let layoutHash: String
      let audioFile: String
      var ownVoiceAudioFile: String?
      let person: UUID?
      var claimsOwner = false
    }
    struct ProfileVersion: Equatable, Hashable, Sendable {
      let id: UUID
      let generation: Int
      let sampleSetVersion: Int
    }
    fileprivate(set) var items: [Item]
    fileprivate(set) var profiles: [ProfileVersion]
    init(items: [Item] = [], profiles: [ProfileVersion] = []) {
      self.items = items
      self.profiles = profiles
    }
    var changes: Int { items.count }
  }

  private struct Profile {
    let id: UUID
    let generation: Int
    let sampleSetVersion: Int
    let isSelf: Bool
    let vectors: [[Float]]
    var version: Plan.ProfileVersion {
      .init(id: id, generation: generation, sampleSetVersion: sampleSetVersion)
    }
  }

  func run(
    apply: Bool, recordings: Set<UUID>? = nil, isCancelled: () -> Bool = { false },
    progress: (Int, Int) -> Void = { _, _ in }
  ) throws -> Int {
    let result = try pass(
      apply: apply, recordings: recordings, isCancelled: isCancelled, progress: progress)
    return apply ? result.written : result.plan.changes
  }

  func plan(isCancelled: () -> Bool = { false }, progress: (Int, Int) -> Void = { _, _ in }) throws
    -> Plan
  {
    try pass(apply: false, recordings: nil, isCancelled: isCancelled, progress: progress).plan
  }

  func apply(
    _ plan: Plan, isCancelled: () -> Bool = { false }, progress: (Int, Int) -> Void = { _, _ in }
  ) throws -> Int {
    if try !history.unfinishedPurges().isEmpty { try coordinator.resumePendingPurges() }
    let profiles = try compatibleProfiles()
    guard Set(profiles.map(\.version)) == Set(plan.profiles) else { throw Failure.inputChanged }
    for recording in Set(plan.items.map(\.recording)) {
      let expected = plan.items.first { $0.recording == recording }
      guard let transcript = try history.load(recording),
        SpeakerLayout.hash(of: transcript.segments)
          == expected?.layoutHash,
        plan.items.allSatisfy({
          $0.recording != recording
            || ($0.audioFile == transcript.audioFile
              && ($0.ownVoiceAudioFile == nil
                || $0.ownVoiceAudioFile == transcript.ownVoiceAudioFile))
        })
      else { throw Failure.inputChanged }
    }
    var written = 0
    var layouts: [UUID: String] = [:]
    let ordered = plan.items.filter(\.claimsOwner) + plan.items.filter { !$0.claimsOwner }
    for (index, item) in ordered.enumerated() {
      progress(index, plan.items.count)
      if isCancelled() { throw Cancelled(written: written) }
      if item.claimsOwner {
        let expected = DictationOwnerClaim.Expected(
          slot: item.slot, layoutHash: item.layoutHash, audioFile: item.audioFile,
          ownVoiceAudioFile: item.ownVoiceAudioFile)
        let hash = try ownerClaim(profiles).claim(item.recording, expected: expected)
        afterClaim?(item.recording)
        if let hash {
          layouts[item.recording] = hash
          written += 1
        }
        continue
      }
      let winner = profiles.first { $0.id == item.person }
      if item.person != nil, winner == nil { throw Failure.inputChanged }
      let run: MatchingRun
      do {
        run = try history.beginMatchingRun(
          recording: item.recording, slot: item.slot, modelID: voice.analyzer.gate.modelID,
          expectedLayoutHash: layouts[item.recording] ?? item.layoutHash,
          expectedAudioFile: item.audioFile, expectedOwnVoiceAudioFile: item.ownVoiceAudioFile)
      } catch VoiceLinkError.slotMissing, VoiceLinkError.layoutMismatch,
        VoiceLinkError.recordingMissing
      {
        continue
      }
      if isCancelled() { throw Cancelled(written: written) }
      if try write(winner, run: run) { written += 1 }
    }
    progress(plan.items.count, plan.items.count)
    if isCancelled() { throw Cancelled(written: written) }
    return written
  }

  private func pass(
    apply: Bool, recordings: Set<UUID>?, isCancelled: () -> Bool, progress: (Int, Int) -> Void
  ) throws -> (plan: Plan, written: Int) {
    if try !history.unfinishedPurges().isEmpty {
      guard apply else { throw Failure.deletionUnfinished }
      try coordinator.resumePendingPurges()
    }
    let profiles = try compatibleProfiles()
    var plan = Plan(profiles: profiles.map(\.version))
    var written = 0
    let summaries = try history.list().filter { recordings?.contains($0.id) ?? true }
    records: for (index, summary) in summaries.enumerated() {
      progress(index, summaries.count)
      let loaded: FileTranscript?
      do { loaded = try history.load(summary.id) } catch {
        skipped(error)
        continue
      }
      guard var transcript = loaded, let audioName = transcript.audioFile,
        audioURL(audioName) != nil
      else { continue }
      var layout = SpeakerLayout.hash(of: transcript.segments)
      afterRecordRead?(summary.id)
      var samplesByFile: [URL: [Float]] = [:]
      var claimed: String?
      let claim = ownerClaim(profiles)
      do {
        if let slot = try claim.decide(transcript, category: summary.category),
          try !hasManualChoice(summary.id, slot, layout)
        {
          if apply {
            if isCancelled() { throw Cancelled(written: written) }
            if try claim.run(summary.id) {
              written += 1
              guard let again = try history.load(summary.id) else { continue }
              transcript = again
              layout = SpeakerLayout.hash(of: again.segments)
            }
          } else {
            claimed = slot
            plan.items.append(
              Plan.Item(
                recording: summary.id, slot: slot, layoutHash: layout, audioFile: audioName,
                ownVoiceAudioFile: transcript.ownVoiceAudioFile, person: nil, claimsOwner: true))
          }
        }
      } catch let error as Cancelled {
        throw error
      } catch {
        skipped(error)
      }
      guard !profiles.isEmpty else { continue }
      for slot in replySlots(transcript.segments) where slot != claimed {
        let onMicrophone = MicrophoneSpeakers.isMicrophone(slot, in: transcript.segments)
        let ownVoiceName = onMicrophone ? transcript.ownVoiceAudioFile : nil
        guard
          let url = audioURL(
            MicrophoneSpeakers.track(
              of: slot, in: transcript.segments, main: audioName,
              microphone: transcript.ownVoiceAudioFile, isDictation: summary.category == .dictation)
          )
        else { continue }
        if isCancelled() { throw Cancelled(written: written) }
        var run: MatchingRun?
        if apply {
          do {
            run = try history.beginMatchingRun(
              recording: summary.id, slot: slot, modelID: voice.analyzer.gate.modelID,
              expectedLayoutHash: layout, expectedAudioFile: audioName,
              expectedOwnVoiceAudioFile: ownVoiceName)
          } catch VoiceLinkError.slotMissing, VoiceLinkError.layoutMismatch,
            VoiceLinkError.recordingMissing
          {
            continue
          }
        }
        guard let links = try history.linksSnapshot(for: summary.id), links.layoutHash == layout
        else { continue }
        let rows = links.rows.filter { $0.speakerSlot == slot }
        guard !rows.contains(where: { $0.kind == .manualAssign }) else { continue }
        let rejected = Set(rows.filter { $0.kind == .manualReject }.map(\.personID))
        let before = rows.first {
          $0.kind == .auto && !$0.stale && $0.layoutHash == links.layoutHash
        }
        let allowed = profiles.filter { !$0.isSelf && !rejected.contains($0.id) }
        var winner: Profile?
        if !allowed.isEmpty {
          if samplesByFile[url] == nil {
            do { samplesByFile[url] = try Self.readSamples(url) } catch {
              skipped(error)
              continue records
            }
          }
          winner = try match(
            slot: slot, segments: transcript.segments, samples: samplesByFile[url] ?? [],
            profiles: allowed)
        }
        let unchanged = before?.personID == winner?.id && (winner == nil || before?.mode == mode)
        if unchanged { continue }
        if let run {
          if isCancelled() { throw Cancelled(written: written) }
          if try !write(winner, run: run) { continue }
          written += 1
        }
        plan.items.append(
          Plan.Item(
            recording: summary.id, slot: slot, layoutHash: layout, audioFile: audioName,
            ownVoiceAudioFile: ownVoiceName, person: winner?.id))
      }
    }
    progress(summaries.count, summaries.count)
    if isCancelled() { throw Cancelled(written: written) }
    return (plan, written)
  }

  private func ownerClaim(_ profiles: [Profile]) -> DictationOwnerClaim {
    let vectors = profiles.filter(\.isSelf).flatMap(\.vectors)
    let voice = voice
    return DictationOwnerClaim(
      history: history, audioDirectory: audioDirectory,
      owner: vectors.isEmpty ? nil : OwnerVoiceReference(vectors: vectors, makeVoice: { voice }))
  }

  private func hasManualChoice(_ recording: UUID, _ slot: String, _ layout: String) throws -> Bool {
    guard let links = try history.linksSnapshot(for: recording) else { return false }
    return links.rows.contains {
      $0.speakerSlot == slot && ($0.kind == .manualAssign || $0.kind == .manualReject)
    }
  }

  private func skipped(_ error: Error) {
    DiagnosticLog.shared.event("people-rematch", "record_skipped", "error_type=\(type(of: error))")
  }

  private func compatibleProfiles() throws -> [Profile] {
    guard let people = try coordinator.existingPeople() else { return [] }
    let modelID = voice.analyzer.gate.modelID
    let dimension = voice.analyzer.gate.dimension
    var profiles: [Profile] = []
    for person in try people.people() where person.enabled {
      let vectors = try people.samples(of: person.id)
        .filter { $0.modelID == modelID && $0.dim == dimension }
        .map { try people.vector(of: $0.id) }
      if !vectors.isEmpty {
        profiles.append(
          Profile(
            id: person.id, generation: person.generation, sampleSetVersion: person.sampleSetVersion,
            isSelf: person.isSelf, vectors: vectors))
      }
    }
    return profiles
  }

  private func match(
    slot: String, segments: [TranscriptSegment], samples: [Float], profiles: [Profile]
  ) throws -> Profile? {
    let matcher = try VoiceProfileMatcher(
      profiles: profiles.map { .init(label: $0.id.uuidString, vectors: $0.vectors) })
    let own = segments.filter { $0.speakerID == slot }
    let outcome = try SpeakerProfileMatching.match(segments: own, matcher: matcher) {
      try voice.vector(samples: samples, start: $0.start, end: $0.end)
    }
    guard let decision = outcome.speakers.first(where: { $0.speaker == slot })?.decision,
      decision.verdict == .match, let label = decision.candidate
    else { return nil }
    return profiles.first { $0.id.uuidString == label }
  }

  private func write(_ winner: Profile?, run: MatchingRun) throws -> Bool {
    do {
      if let winner {
        try coordinator.commitAutoResult(
          run, person: winner.id, expectedGeneration: winner.generation, modelID: run.modelID,
          mode: mode)
      } else {
        try history.clearAutoResult(run)
      }
      return true
    } catch VoiceLinkError.resultRejected, VoiceLinkError.slotMissing,
      VoiceLinkError.layoutMismatch, VoiceLinkError.recordingMissing
    {
      return false
    }
  }

  private func replySlots(_ segments: [TranscriptSegment]) -> [String] {
    Set(
      segments.compactMap {
        SpeakerProfileMatching.isReply(speakerID: $0.speakerID) ? $0.speakerID : nil
      }
    ).sorted()
  }

  private func audioURL(_ name: String?) -> URL? { Self.audioURL(name, in: audioDirectory) }

  static func audioURL(_ name: String?, in directory: URL) -> URL? {
    guard let name, !name.isEmpty, name == (name as NSString).lastPathComponent else { return nil }
    let url = directory.appendingPathComponent(name)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  static func readSamples(_ url: URL) throws -> [Float] {
    let reader = try AudioFileReader(url: url)
    return PCM16.roundTrip(try reader.read(0..<reader.sampleCount, session: RecognitionSession()))
  }
}
