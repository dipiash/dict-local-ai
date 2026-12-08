import DictApplication
import DictCore

@MainActor
final class MeetingTracks {
  typealias Update = @MainActor @Sendable ([TranscriptSegment], Double) -> Void
  typealias Failure = @MainActor @Sendable (Error) -> Void
  typealias Finalize = @MainActor @Sendable ([TranscriptSegment], DiarizationAudit) -> Void
  typealias Partial = @MainActor @Sendable ([TranscriptSegment]) -> Void
  typealias OwnFinalize = @MainActor @Sendable (MicrophoneSpeakers.Final) -> Void

  @MainActor fileprivate final class Merge {
    var merger = OwnVoiceMerger()
    var finalized = false
    var resolving: Task<Void, Never>?
    var ownerSimilarity: [String: Double] = [:]
    var microphoneFailure: Error?
    var waitingForOwnVoice = false
    var pendingFinal: (@MainActor () -> Void)?
  }

  let system: any MeetingRecognizingPipeline
  let ownVoice: (any MeetingRecognizingPipeline)?
  var microphoneFailure: Error? { merge.microphoneFailure }
  var ownerSimilarity: [String: Double] { merge.ownerSimilarity }
  private let merge: Merge
  private let onPartial: Partial

  private init(
    system: any MeetingRecognizingPipeline, ownVoice: (any MeetingRecognizingPipeline)?,
    merge: Merge, onPartial: @escaping Partial
  ) {
    self.system = system
    self.ownVoice = ownVoice
    self.merge = merge
    self.onPartial = onPartial
  }

  static func make(
    makeSystem: (@escaping Update, @escaping Failure, @escaping Finalize) async throws
      -> any MeetingRecognizingPipeline,
    makeOwnVoice: (
      (@escaping Update, @escaping Failure, @escaping OwnFinalize) async throws
        -> any MeetingRecognizingPipeline
    )?,
    onUpdate: @escaping Update, onFailure: @escaping Failure, onFinalize: @escaping Finalize,
    onOwnVoiceFailure: @escaping Failure = { _ in },
    onPartial: @escaping Partial = { _ in }
  ) async throws -> MeetingTracks {
    let merge = Merge()
    merge.waitingForOwnVoice = makeOwnVoice != nil
    let system = try await makeSystem(
      { segments, until in
        onUpdate(segments, until)
        let ready = merge.merger.addSystem(segments, until: until)
        if !ready.isEmpty { onUpdate(ready, until) }
      }, onFailure,
      { segments, audit in
        let publish: @MainActor () -> Void = {
          merge.finalized = true
          let plan = merge.merger.beginFinal(system: segments)
          if let result = plan.immediate() {
            merge.ownerSimilarity = result.ownerSimilarity
            onFinalize(result.segments, audit)
            return
          }
          merge.resolving = Task { @MainActor in
            let result = await plan.resolve()
            merge.ownerSimilarity = result.ownerSimilarity
            onFinalize(result.segments, audit)
          }
        }
        if merge.waitingForOwnVoice {
          merge.pendingFinal = publish
        } else {
          publish()
        }
      })
    guard let makeOwnVoice else {
      return MeetingTracks(system: system, ownVoice: nil, merge: merge, onPartial: onPartial)
    }
    do {
      let ownVoice = try await makeOwnVoice(
        { segments, until in
          let ready = merge.merger.addOwn(segments)
          if !ready.isEmpty { onUpdate(ready, until) }
        },
        { error in
          merge.microphoneFailure = merge.microphoneFailure ?? error
          onOwnVoiceFailure(error)
        },
        { result in merge.merger.replaceOwn(result) })
      return MeetingTracks(
        system: system, ownVoice: ownVoice, merge: merge, onPartial: onPartial)
    } catch {
      system.cancel()
      throw error
    }
  }

  static func make(
    recognizer: any MeetingRecognizing, withOwnVoice: Bool,
    onUpdate: @escaping Update, onFailure: @escaping Failure, onFinalize: @escaping Finalize,
    onOwnVoiceFailure: @escaping Failure, onPartial: @escaping Partial = { _ in }
  ) async throws -> MeetingTracks {
    try await make(
      makeSystem: {
        try await recognizer.makeMeetingPipeline(onUpdate: $0, onFailure: $1, onFinalize: $2)
      },
      makeOwnVoice: withOwnVoice
        ? { try await recognizer.makeOwnVoicePipeline(onUpdate: $0, onFailure: $1, onFinalize: $2) }
        : nil,
      onUpdate: onUpdate, onFailure: onFailure, onFinalize: onFinalize,
      onOwnVoiceFailure: onOwnVoiceFailure, onPartial: onPartial)
  }

  func finish(completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void) {
    guard let ownVoice else {
      system.finish(completion: completion)
      return
    }
    let system = system
    let merge = merge
    let onPartial = onPartial
    ownVoice.finish { _ in
      merge.waitingForOwnVoice = false
      let pendingFinal = merge.pendingFinal
      merge.pendingFinal = nil
      pendingFinal?()
      system.finish { result in
        if case .failure = result, !merge.finalized {
          merge.finalized = true
          let plan = merge.merger.beginPartial()
          if let value = plan.immediate() {
            onPartial(value.segments)
          } else {
            merge.resolving = Task { @MainActor in
              let value = await plan.resolve()
              merge.ownerSimilarity = value.ownerSimilarity
              onPartial(value.segments)
            }
          }
        }
        guard let pending = merge.resolving else {
          completion(result)
          return
        }
        Task { @MainActor in
          await pending.value
          completion(result)
        }
      }
    }
  }

  func cancel() {
    system.cancel()
    ownVoice?.cancel()
  }
}
