import DictApplication
import DictCore
import DictStorage
import Foundation

struct DictationOwnerClaim {
  let history: RecordingStore
  let audioDirectory: URL
  let owner: OwnerVoiceReference?

  struct Expected {
    let slot: String
    let layoutHash: String
    let audioFile: String?
    let ownVoiceAudioFile: String?
  }

  private func inputs(of loaded: FileTranscript, category: RecordingCategory?) -> (
    own: [TranscriptSegment], url: URL?
  )? {
    let own = loaded.segments.filter {
      $0.channel == OwnVoice.channel && SpeakerProfileMatching.isReply(speakerID: $0.speakerID)
    }
    guard !loaded.segments.contains(where: { $0.speakerID == OwnVoice.speakerID }),
      let first = own.first?.speakerID
    else { return nil }
    let name = MicrophoneSpeakers.track(
      of: first, in: loaded.segments, main: loaded.audioFile,
      microphone: loaded.ownVoiceAudioFile, isDictation: category == .dictation)
    let url = HistoryReidentification.audioURL(name, in: audioDirectory)
    guard owner == nil || url != nil else { return nil }
    return (own, url)
  }

  func decide(_ loaded: FileTranscript, category: RecordingCategory?) throws -> String? {
    guard let (own, url) = inputs(of: loaded, category: category) else { return nil }
    guard let owner, let url else { return MicrophoneSpeakers.loneCluster(of: own) }
    let samples = try HistoryReidentification.readSamples(url)
    let voice = try owner.makeVoice()
    let rate = VoiceSampleAudio.sampleRate
    return try MicrophoneSpeakers.matchingOwnerCluster(segments: own, matcher: try owner.matcher())
    {
      parts in
      let audio = parts.flatMap { part -> ArraySlice<Float> in
        let first = min(samples.count, max(0, Int((part.start * Double(rate)).rounded())))
        let last = min(samples.count, max(first, Int((part.end * Double(rate)).rounded())))
        return samples[first..<last]
      }
      return try voice.vector(samples: audio, start: 0, end: Double(audio.count) / Double(rate))
    }
  }

  func run(_ recording: UUID, expected: Expected? = nil) throws -> Bool {
    try claim(recording, expected: expected) != nil
  }

  func claim(_ recording: UUID, expected: Expected? = nil) throws -> String? {
    guard let loaded = try history.load(recording) else { return nil }
    let category = try history.category(of: recording)
    guard let (own, _) = inputs(of: loaded, category: category) else { return nil }
    let layout = SpeakerLayout.hash(of: loaded.segments)
    if let expected,
      expected.layoutHash != layout || expected.audioFile != loaded.audioFile
        || expected.ownVoiceAudioFile != loaded.ownVoiceAudioFile
    {
      return nil
    }
    var runs: [String: MatchingRun] = [:]
    for slot in Set(own.compactMap(\.speakerID)) {
      do {
        runs[slot] = try history.beginMatchingRun(
          recording: recording, slot: slot, modelID: VoiceProfileModel.id,
          expectedLayoutHash: layout, expectedAudioFile: loaded.audioFile,
          expectedOwnVoiceAudioFile: loaded.ownVoiceAudioFile)
      } catch VoiceLinkError.slotMissing, VoiceLinkError.layoutMismatch,
        VoiceLinkError.recordingMissing
      {
        return nil
      }
    }
    guard let slot = try decide(loaded, category: category), let run = runs[slot],
      expected == nil || expected?.slot == slot
    else { return nil }
    var renamed = loaded
    renamed.segments = loaded.segments.map {
      $0.speakerID == slot
        ? TranscriptSegment(
          start: $0.start, end: $0.end, text: $0.text, speakerID: OwnVoice.speakerID,
          channel: $0.channel, words: $0.words)
        : $0
    }
    do {
      return try history.renameSlot(
        run, to: OwnVoice.speakerID, transcript: renamed, expecting: loaded)
    } catch VoiceLinkError.resultRejected {
      return nil
    } catch let error as RecordingStorageError where error.kind == .conflict {
      return nil
    }
  }
}
