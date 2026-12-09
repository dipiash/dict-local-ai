import DictCore
import Foundation

@MainActor
public struct DictationWorkflow {
  public static let maximumSeconds = FileTranscript.maximumSeconds
  private let modes: ModeCoordinator
  private let writer: @Sendable () throws -> any RecordingWriter
  private let journal: (any MeetingJournalPort)?

  public init(
    modes: ModeCoordinator, writer: @escaping @Sendable () throws -> any RecordingWriter,
    journal: (any MeetingJournalPort)? = nil
  ) {
    self.modes = modes
    self.writer = writer
    self.journal = journal
  }

  public func start(enabled: Bool, phase: DictationPhase) -> ModeCoordinator.Lease? {
    guard enabled, phase.canStart else { return nil }
    return modes.acquire(.dictation)
  }

  public enum Busy: String, Sendable { case meeting, file, none }

  /// The mode that blocks dictation from starting, for the message and the log.
  public var busy: Busy {
    switch modes.active {
    case .meeting: .meeting
    case .file: .file
    case .dictation, nil: .none
    }
  }

  public nonisolated func linkAudio(_ name: String, to id: UUID) throws {
    if let journal {
      try journal.linkAudio(name, to: id)
    } else {
      try writer().setAudioReference(id: id, name: name)
    }
  }

  public func beginRecord(_ transcript: FileTranscript, saveHistory: Bool) -> UUID? {
    guard saveHistory, let journal else { return nil }
    return journal.begin(transcript)
  }

  public func beginRetry(_ id: UUID?, with transcript: FileTranscript) {
    guard let id else { return }
    journal?.beginRetry(id, with: transcript)
  }

  public nonisolated func unlinkAudio(of id: UUID) throws {
    if let journal {
      try journal.unlinkAudio(of: id)
    } else {
      try writer().clearAudioReference(id: id)
    }
  }

  public func appendToRecord(_ segments: [TranscriptSegment], until: Double) {
    journal?.append(segments, until: until)
  }

  public func interruptRecord(duration: Double) {
    journal?.finish(duration: duration, complete: false)
  }

  public func deleteRecord(_ id: UUID?) throws {
    guard let id else { return }
    try journal?.delete(id)
  }

  public func canRetry(phase: DictationPhase) -> Bool {
    phase == .failed || phase == .interrupted
  }

  public func retry() -> ModeCoordinator.Lease? { modes.acquire(.dictation) }

  public func release(_ lease: ModeCoordinator.Lease?) { modes.release(lease) }

  public func shouldFinish(elapsed: Int, sampleCount: Int) -> Bool {
    elapsed >= Self.maximumSeconds || sampleCount >= AudioWindow.maximumSamples
  }

  public func finish(
    _ completion: DictationCompletion,
    saveHistory: Bool,
    id: UUID = UUID(),
    insertText: String? = nil,
    recordExists: Bool = false,
    insert: (String) -> TextInsertionOutcome = { _ in .unavailable },
    insertInEditor: (String) -> Bool = { _ in false },
    copy: (String) -> Bool
  ) -> (delivery: DictationCompletion.Delivery, history: Result<Void, Error>?) {
    let history: Result<Void, Error>? =
      saveHistory
      ? Result {
        let transcript = completion.transcript
        if recordExists, let journal {
          _ = try journal.save(transcript, to: id)
          journal.finish(duration: transcript.duration, complete: true)
        } else {
          _ = try writer().create(
            transcript, category: .dictation, id: id, date: transcript.startedAt ?? Date())
        }
      } : nil
    let text = insertText ?? completion.text
    switch insert(text) {
    case .inserted: return (.inserted, history)
    case .pasteRequested: return (.pasteRequested, history)
    case .copied: return (.copied, history)
    case .retained: return (.retained, history)
    case .unavailable:
      if insertInEditor(text) { return (.inserted, history) }
      return (copy(text) ? .copied : .retained, history)
    }
  }
}

public protocol DictationCapturing: Sendable {
  var count: Int { get }
  var level: Float { get }
  var stalled: Bool { get }
  func drain() -> [Float]
  func attach(sink: @escaping @Sendable ([Float]) -> Void)
  func erase()
  func start(deviceID: String, requestID: UUID) async throws
  func stop(requestID: UUID, discard: Bool) async
  func stopAndDrain(requestID: UUID) async -> [Float]
}

public protocol DictationRecognizingPipeline: Sendable {
  @discardableResult func append(samples: [Float], at start: Double) -> Bool
  func finish(completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void)
  func cancel()
  func waitForDrain() async
  @discardableResult
  func requestPreview(completion: @escaping @MainActor @Sendable (String, Int) -> Void) -> Bool
  @discardableResult
  func cancelPreview() -> PreviewPassState
}

public enum PreviewPassState: String, Sendable {
  case idle, queued, decoding
}

public protocol DictationRecognizing: Sendable {
  func makeDictationPipeline(
    onUpdate: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void,
    onFailure: @escaping @MainActor @Sendable (Error) -> Void
  ) async throws -> any DictationRecognizingPipeline
}
