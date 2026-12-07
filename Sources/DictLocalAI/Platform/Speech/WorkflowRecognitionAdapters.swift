import DictApplication
import DictCore

extension RecognitionService: FileRecognizing, MeetingRecognizing {
  func makeMeetingPipeline(
    onUpdate: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void,
    onFailure: @escaping @MainActor @Sendable (Error) -> Void,
    onFinalize: @escaping @MainActor @Sendable ([TranscriptSegment], DiarizationAudit) -> Void
  ) async throws -> any MeetingRecognizingPipeline {
    try await makePipeline(onUpdate: onUpdate, onFailure: onFailure, onFinalize: onFinalize)
  }

  func makeOwnVoicePipeline(
    onUpdate: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void,
    onFailure: @escaping @MainActor @Sendable (Error) -> Void,
    onFinalize: @escaping @MainActor @Sendable (MicrophoneSpeakers.Final) -> Void
  ) async throws -> any MeetingRecognizingPipeline {
    try await makePipeline(
      ownVoice: true, ownerVoice: ownerVoiceProvider.withLock { $0 }?(), onUpdate: onUpdate,
      onFailure: onFailure, onOwnFinal: onFinalize)
  }
}

extension MeetingRecognitionPipeline: MeetingRecognizingPipeline {}
extension MeetingAudioCapture: MeetingCapturing {}
