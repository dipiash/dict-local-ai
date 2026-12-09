import DictApplication
import DictCore
import DictStorage
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@MainActor
final class DictationMatchWiringTests: IsolatedTestCase {
  private final class Capture: DictationCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Float] = []
    var count: Int { 0 }
    var level: Float { 0 }
    var stalled: Bool { false }
    func drain() -> [Float] { [] }
    func attach(sink: @escaping @Sendable ([Float]) -> Void) {
      sink(lock.withLock { pending })
    }
    func erase() {}
    func start(deviceID: String, requestID: UUID) async throws {
      lock.withLock { pending = [Float](repeating: 0.2, count: 32_000) }
    }
    func stop(requestID: UUID, discard: Bool) async {}
    func stopAndDrain(requestID: UUID) async -> [Float] { [] }
  }

  private struct Failure: Error {}

  private final class Pipeline: DictationRecognizingPipeline, @unchecked Sendable {
    let fails: Bool
    let update: @MainActor @Sendable ([TranscriptSegment], Double) -> Void
    init(fails: Bool, update: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void)
    {
      self.fails = fails
      self.update = update
    }
    func append(samples: [Float], at start: Double) -> Bool { true }
    func finish(completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void) {
      let fails = fails
      let update = update
      Task { @MainActor in
        if fails {
          completion(.failure(Failure()))
        } else {
          update(
            [
              TranscriptSegment(
                start: 0, end: 1, text: "hello", speakerID: "1", channel: "microphone")
            ],
            1)
          completion(.success(()))
        }
      }
    }
    func cancel() {}
    func waitForDrain() async {}
    func requestPreview(completion: @escaping @MainActor @Sendable (String, Int) -> Void) -> Bool {
      false
    }
    func cancelPreview() -> PreviewPassState { .idle }
  }

  private final class Recognizer: DictationRecognizing, @unchecked Sendable {
    let failFirst: Bool
    let made = Mutex(0)
    init(failFirst: Bool) { self.failFirst = failFirst }
    func makeDictationPipeline(
      onUpdate: @escaping @MainActor @Sendable ([TranscriptSegment], Double) -> Void,
      onFailure: @escaping @MainActor @Sendable (Error) -> Void
    ) async throws -> any DictationRecognizingPipeline {
      let number = made.withLock { value -> Int in
        value += 1
        return value
      }
      return Pipeline(fails: failFirst && number == 1, update: onUpdate)
    }
  }

  private final class Scene: @unchecked Sendable {
    let matched = Mutex<[UUID]>([])
    let gate = DispatchSemaphore(value: 0)
    var session: DictationSession!
  }

  private func scene(failFirst: Bool, folder: URL) -> Scene {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let preferences = Preferences(storage: UserDefaultsPreferences(defaults: defaults))
    preferences.saveHistory = true
    preferences.saveAudio = true
    let database = folder.appendingPathComponent("recordings.sqlite3")
    let audioDirectory = HistoryAudioFile.directory(in: folder)
    let scene = Scene()
    let session = DictationSession(
      preferences: preferences, hotkeys: Hotkeys(accessibility: { false }, tapDriver: .inert),
      recognizer: Recognizer(failFirst: failFirst),
      makeAudio: { _ in Capture() },
      workflow: DictationWorkflow(
        modes: ModeCoordinator(),
        writer: { try RecordingStore(url: database, audioDirectory: audioDirectory) }),
      historySaved: {}, historySaveFailed: { _ in },
      matchSaved: { [scene] id in
        scene.matched.withLock { $0.append(id) }
        scene.gate.wait()
      })
    session.ready = { true }
    session.microphoneAuthorized = { true }
    session.accessibilityGranted = { true }
    session.insertText = { _, _, _ in .inserted }
    session.copyText = { _ in true }
    scene.session = session
    return scene
  }

  private func until(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<200 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(50))
    }
    XCTFail("Timed out: \(what)")
  }

  private func withFolder(_ body: (URL) async -> Void) async {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "dict-dictation-wiring-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    await body(folder)
    try? FileManager.default.removeItem(at: folder)
  }

  func testReleaseBeforePipelinePreparationCancelsHoldDictation() async {
    await withFolder { folder in
      let scene = scene(failFirst: false, folder: folder)
      scene.session.start(handsFree: false)
      scene.session.finish()
      XCTAssertEqual(scene.session.phase, .idle)
      await Task.yield()
      XCTAssertEqual(scene.session.phase, .idle)
      XCTAssertEqual(scene.matched.withLock { $0.count }, 0)
    }
  }

  func testASavedDictationStartsTheMatchAndTheResultDoesNotWaitForIt() async {
    await withFolder { folder in
      let scene = scene(failFirst: false, folder: folder)
      scene.session.start(handsFree: true)
      await until("recording") { scene.session.phase == .recording }
      scene.session.finish()
      await until("the match is called") { scene.matched.withLock { $0.count } == 1 }
      XCTAssertEqual(scene.session.text, "hello")
      XCTAssertNotEqual(scene.session.phase, .processing)
      scene.gate.signal()
    }
  }

  func testARetryStartsTheMatchAgain() async {
    await withFolder { folder in
      let scene = scene(failFirst: true, folder: folder)
      scene.session.start(handsFree: true)
      await until("recording") { scene.session.phase == .recording }
      scene.session.finish()
      await until("failed") { scene.session.phase == .failed }
      XCTAssertEqual(scene.matched.withLock { $0.count }, 0, "a failed dictation is not matched")
      scene.session.retry()
      await until("the match is called after the retry") {
        scene.matched.withLock { $0.count } == 1
      }
      XCTAssertEqual(scene.session.text, "hello")
      XCTAssertNotEqual(scene.session.phase, .processing)
      scene.gate.signal()
    }
  }
}
