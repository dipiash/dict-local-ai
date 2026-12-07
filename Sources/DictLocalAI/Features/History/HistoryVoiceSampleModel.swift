import Combine
import DictCore
import DictStorage
import Foundation

@MainActor
final class HistoryVoiceSampleModel: ObservableObject {
  struct Target: Equatable {
    let recording: UUID
    let slot: String
    let person: UUID
  }

  enum Phase: Equatable {
    case idle
    case confirming(Target)
    case checking(Target)
    case saved(Target, note: String?)
    case refused(Target, String)
    case failed(Target, String)

    var target: Target? {
      switch self {
      case .idle: nil
      case .confirming(let target), .checking(let target), .saved(let target, _),
        .refused(let target, _), .failed(let target, _):
        target
      }
    }
  }

  @Published private(set) var phase = Phase.idle

  private let saver: any HistorySampleSaving
  private let reader: any VoiceSampleFileReading
  private let makeAnalyzer: @Sendable () throws -> any VoiceSampleAnalyzing
  private let onSaved: () async -> Void

  init(
    saver: any HistorySampleSaving, reader: any VoiceSampleFileReading = AudioFileSampleReader(),
    makeAnalyzer: @escaping @Sendable () throws -> any VoiceSampleAnalyzing,
    onSaved: @escaping () async -> Void
  ) {
    self.saver = saver
    self.reader = reader
    self.makeAnalyzer = makeAnalyzer
    self.onSaved = onSaved
  }

  var isChecking: Bool {
    if case .checking = phase { return true }
    return false
  }

  func begin(_ target: Target, isSelf: Bool, segments: [TranscriptSegment] = []) {
    guard !isChecking else { return }
    phase =
      isSelf && !MicrophoneSpeakers.isMicrophone(target.slot, in: segments)
      ? .refused(target, L10n.text("speaker-link.sample-self-mic")) : .confirming(target)
  }

  func close() {
    guard !isChecking else { return }
    phase = .idle
  }

  func add(
    to person: PersonChoice, target: Target, segments: [TranscriptSegment],
    audio: HistoryVoiceSample.Audio, consented: Bool
  ) async {
    guard consented, phase == .confirming(target), target.person == person.id,
      !(person.isSelf && !MicrophoneSpeakers.isMicrophone(target.slot, in: segments)),
      HistoryVoiceSample.track(of: target.slot, segments: segments, in: audio) != nil
    else { return }
    phase = .checking(target)
    let saver = saver
    let reader = reader
    let makeAnalyzer = makeAnalyzer
    let locale = Locale.current.identifier
    do {
      let raw = try await Task.detached {
        let analyzer = try makeAnalyzer()
        return VoiceSampleEnrollment.run(
          source: {
            try HistoryVoiceSample.source(
              of: target.slot, segments: segments, audio: audio, reader: reader)
          },
          analyzer: analyzer, saver: Adapter(saver: saver, target: target), person: person.id,
          isSelf: person.isSelf,
          locale: locale, kind: .historyTurns)
      }.value
      switch raw {
      case .saved(let trimmed):
        phase = .saved(
          target, note: trimmed ? L10n.text("people.import-first-60-seconds") : nil)
        await onSaved()
      case .refused(let code):
        phase = .refused(target, VoiceSampleImportModel.message(for: code))
      case .failed(let error):
        phase = .failed(target, Self.message(for: error))
      }
    } catch {
      phase = .failed(target, Self.message(for: error))
    }
  }

  private static func message(for error: Error) -> String {
    switch error as? HistorySampleError {
    case .ownVoiceNeedsMicrophone: L10n.text("speaker-link.sample-self-mic")
    case .assignmentChanged: L10n.text("speaker-link.sample-assignment-changed")
    case nil: VoiceSampleImportModel.message(forFile: error)
    }
  }

  private struct Adapter: VoiceSampleSaving {
    let saver: any HistorySampleSaving
    let target: Target
    func save(
      _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
      source: SampleSource
    ) throws {
      try saver.saveHistorySample(
        accepted, recording: target.recording, slot: target.slot, person: person, locale: locale)
    }
  }
}

struct SpeakerSampleSource {
  let audio: HistoryVoiceSample.Audio
  let segments: [TranscriptSegment]
}
