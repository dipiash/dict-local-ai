import DictCore
import Foundation

public struct FileRecognitionOutput: Sendable {
  public let segments: [TranscriptSegment]
  public let diarizationMethod: String
  public let audit: DiarizationAudit?
  public let asrWarnings: [String]
  public let splitCandidates: [DiarizationSplitReview.Candidate]

  public init(
    segments: [TranscriptSegment], diarizationMethod: String, audit: DiarizationAudit?,
    asrWarnings: [String], splitCandidates: [DiarizationSplitReview.Candidate]
  ) {
    self.segments = segments
    self.diarizationMethod = diarizationMethod
    self.audit = audit
    self.asrWarnings = asrWarnings
    self.splitCandidates = splitCandidates
  }

  public static let asrOnlyMethod = "asr-only"
  public static let diarizationFailedMethod = "diarization-failed"

  public static func withoutSpeakers(
    tokens: [RecognizedToken], duration: Double, method: String, warnings: [String] = []
  ) -> FileRecognitionOutput {
    FileRecognitionOutput(
      segments: OfflineTranscriptAligner().align(
        tokens: tokens, turns: [], duration: duration, useSpeakers: false),
      diarizationMethod: method, audit: nil, asrWarnings: warnings, splitCandidates: [])
  }

  public var diarizationFailure: FileDiarizationFailure? {
    diarizationMethod == Self.diarizationFailedMethod
      ? FileDiarizationFailure(message: asrWarnings.first ?? "") : nil
  }

  public var reviewCandidates: [DiarizationAudit.PipelineObservation] {
    (audit?.pipelineObservations ?? []).filter { $0.stage.hasPrefix("nemotron3_candidate_") }
  }
}

public protocol FileRecognizing: Sendable {
  func transcribeFile(
    _ url: URL, session: RecognitionSession,
    identifySpeakers: Bool, compareChunks: Bool,
    update: @escaping @MainActor @Sendable (Double, Double, [TranscriptSegment]) -> Void,
    stage: @escaping @MainActor @Sendable (String) -> Void
  ) async throws -> FileRecognitionOutput
}

public struct FileDiarizationFailure: LocalizedError {
  public let message: String
  public var errorDescription: String? { message }
}

@MainActor
public final class FileTranscriptionWorkflow {
  public enum Blocker { case speechModel, speakerModels, activeRecording }
  public enum Completion {
    case success, warnings, speechOnly, cancelled
    case failed(Error)
    case diarizationFailed(Error)
  }

  private let modes: ModeCoordinator
  private let writer: @Sendable () throws -> any RecordingWriter
  private var lease: ModeCoordinator.Lease?

  public init(
    modes: ModeCoordinator, writer: @escaping @Sendable () throws -> any RecordingWriter
  ) {
    self.modes = modes
    self.writer = writer
  }

  public func blocker(
    ready: () -> Bool, identifySpeakers: Bool, speakerModelsReady: () -> Bool
  ) -> Blocker? {
    guard ready() else { return .speechModel }
    guard !identifySpeakers || speakerModelsReady() else { return .speakerModels }
    return modes.active == nil ? nil : .activeRecording
  }

  public func begin(
    ready: () -> Bool, identifySpeakers: Bool, speakerModelsReady: () -> Bool
  ) -> Bool {
    guard
      blocker(
        ready: ready, identifySpeakers: identifySpeakers, speakerModelsReady: speakerModelsReady
      ) == nil, let acquired = modes.acquire(.file)
    else { return false }
    lease = acquired
    return true
  }

  public func makeTranscript(
    source: String, duration: Double, identifySpeakers: Bool
  ) -> FileTranscript {
    Self.newTranscript(source: source, duration: duration, identifySpeakers: identifySpeakers)
  }

  private static func newTranscript(
    source: String, duration: Double, identifySpeakers: Bool
  ) -> FileTranscript {
    var document = FileTranscript(source: source, duration: duration)
    document.speakerRecognitionEnabled = identifySpeakers
    return document
  }

  public static func completedTranscript(
    source: String, duration: Double, identifySpeakers: Bool, output: FileRecognitionOutput
  ) -> FileTranscript {
    var transcript: FileTranscript? = newTranscript(
      source: source, duration: duration, identifySpeakers: identifySpeakers)
    applyOutput(output, duration: duration, to: &transcript)
    finalize(&transcript, succeeded: true)
    return transcript ?? FileTranscript(source: source, duration: duration)
  }

  public func append(
    _ segments: [TranscriptSegment], source: String, duration: Double, until end: Double,
    identifySpeakers: Bool, to transcript: inout FileTranscript?
  ) {
    if transcript?.duration == 0 {
      transcript = makeTranscript(
        source: source, duration: duration, identifySpeakers: identifySpeakers)
    }
    transcript?.processedUntil = end
    transcript?.segments.append(contentsOf: segments)
  }

  public func apply(
    _ output: FileRecognitionOutput, duration: Double, to transcript: inout FileTranscript?
  ) {
    Self.applyOutput(output, duration: duration, to: &transcript)
  }

  private static func applyOutput(
    _ output: FileRecognitionOutput, duration: Double, to transcript: inout FileTranscript?
  ) {
    transcript?.segments = output.segments
    transcript?.asrWarnings = output.asrWarnings.isEmpty ? nil : output.asrWarnings
    transcript?.diarizationMethod = output.diarizationMethod
    if output.diarizationFailure != nil { transcript?.speakerRecognitionEnabled = false }
    transcript?.processedUntil = duration
  }

  public func finish(
    _ result: Result<Void, Error>,
    transcript: inout FileTranscript?,
    identifySpeakers: Bool
  ) -> Completion {
    var succeeded = false
    if case .success = result { succeeded = true }
    let failedSpeakers =
      succeeded && transcript?.diarizationMethod == FileRecognitionOutput.diarizationFailedMethod
    Self.finalize(&transcript, succeeded: succeeded && !failedSpeakers)
    modes.release(lease)
    lease = nil
    switch result {
    case .success:
      return Self.completion(
        method: transcript?.diarizationMethod, warnings: transcript?.asrWarnings ?? [])
    case .failure(let error):
      if error is CancellationError { return .cancelled }
      if let current = transcript, current.duration > 0,
        current.processedUntil >= current.duration, identifySpeakers
      {
        transcript?.speakerRecognitionEnabled = false
        transcript?.diarizationMethod = FileRecognitionOutput.diarizationFailedMethod
        return .diarizationFailed(error)
      }
      return .failed(error)
    }
  }

  public static func completion(method: String?, warnings: [String]) -> Completion {
    if method == FileRecognitionOutput.diarizationFailedMethod {
      return .diarizationFailed(FileDiarizationFailure(message: warnings.first ?? ""))
    }
    if !warnings.isEmpty { return .warnings }
    return method == FileRecognitionOutput.asrOnlyMethod ? .speechOnly : .success
  }

  public static func completion(of output: FileRecognitionOutput) -> Completion {
    completion(method: output.diarizationMethod, warnings: output.asrWarnings)
  }

  private static func finalize(_ transcript: inout FileTranscript?, succeeded: Bool) {
    transcript?.suggestNames()
    if succeeded { transcript?.complete = true }
  }

  public nonisolated func linkAudio(_ name: String, to id: UUID) throws {
    try writer().setAudioReference(id: id, name: name)
  }

  public nonisolated func markAudioInProgress(_ name: String, for id: UUID) throws {
    try writer().setAudioInProgress(id: id, name: name)
  }

  @discardableResult
  public func saveIfEligible(
    _ transcript: FileTranscript?, enabled: Bool, id: UUID = UUID()
  ) throws -> Bool {
    guard enabled, let transcript, !transcript.segments.isEmpty, transcript.processedUntil > 0
    else { return false }
    _ = try writer().create(
      transcript, category: .file, id: id, date: transcript.startedAt ?? Date())
    return true
  }
}

extension FileTranscriptionWorkflow.Completion {
  public var retryable: Bool {
    switch self {
    case .failed, .diarizationFailed: true
    default: false
    }
  }

  public var sendsFileHook: Bool {
    switch self {
    case .success, .warnings, .speechOnly: true
    case .cancelled, .failed, .diarizationFailed: false
    }
  }

  public var diagnosticOutcome: String {
    switch self {
    case .success, .warnings, .speechOnly: "success"
    case .cancelled: "cancelled"
    case .failed, .diarizationFailed: "failed"
    }
  }
}
