import DictCore
import DictSpeakerEmbedding
import DictStorage
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@MainActor
final class VoiceSampleImportModelTests: IsolatedTestCase {
  private let rate = VoiceSampleAudio.sampleRate

  private struct Reader: VoiceSampleFileReading {
    func source(at url: URL) throws -> VoiceSampleSource {
      VoiceSampleSource(samples: try Self.samples(named: url.lastPathComponent))
    }

    static func samples(named name: String) throws -> [Float] {
      switch name {
      case "broken.wav": throw CocoaError(.fileReadCorruptFile)
      case "long.wav": return [Float](repeating: 0.1, count: 90 * 16_000)
      case "two.wav":
        return [Float](repeating: 0.1, count: 80_000) + [Float](repeating: 0.2, count: 80_000)
      case "short.wav": return [Float](repeating: 0.1, count: 16_000)
      default: return [Float](repeating: 0.1, count: 160_000)
      }
    }
  }

  private struct AlwaysSpeech: SileroFrameModel, Sendable {
    func predict(input: [Float], state: SileroVadState) throws -> (
      probability: Float, state: SileroVadState
    ) { (1, state) }
  }

  private struct Embedder: SpeakerWindowEmbedding {
    var modelName: String { "fake" }
    func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
      windows.map { window in
        let at = min(samples.count - 1, Int(window.start * 16_000) + 100)
        return samples[at] > 0.15 ? [0, 1, 0, 0] : [1, 0, 0, 0]
      }
    }
  }

  private nonisolated static func analyzer() -> VoiceSampleAnalyzer {
    VoiceSampleAnalyzer(
      gate: VoiceEnrollmentGate(modelID: VoiceProfileModel.id, dimension: 4),
      frameModel: AlwaysSpeech(), embedder: Embedder())
  }

  private final class Saver: VoiceSampleSaving, Sendable {
    let saved = Mutex<[(UUID, Bool, [Float])]>([])
    func save(
      _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
      source: SampleSource
    ) throws { saved.withLock { $0.append((person, isSelf, accepted.vector)) } }
  }

  private final class Counter: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
  }

  private func make(_ saver: Saver, counter: Counter = Counter()) -> VoiceSampleImportModel {
    VoiceSampleImportModel(
      saver: saver, reader: Reader(), makeAnalyzer: { Self.analyzer() },
      onSaved: { counter.add() })
  }

  private func urls(_ names: String...) -> [URL] {
    names.map { URL(fileURLWithPath: "/nonexistent/\($0)") }
  }

  private func results(_ model: VoiceSampleImportModel) -> [VoiceSampleImportModel.FileResult] {
    guard case .done(let list) = model.phase else { return [] }
    return list
  }

  func testNothingRunsWithoutConsent() async {
    let saver = Saver()
    let model = make(saver)
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("one.wav"))
    await model.importFiles(consented: false)
    XCTAssertEqual(model.phase, .choosing)
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testOneVoiceIsSavedForTheRightPerson() async {
    let saver = Saver()
    let counter = Counter()
    let model = make(saver, counter: counter)
    let id = UUID()
    model.begin(person: id, name: "Me", isSelf: true)
    model.choose(urls("one.wav"))
    await model.importFiles(consented: true)
    XCTAssertEqual(results(model).map(\.outcome), [.saved])
    let saved = saver.saved.withLock { $0 }
    XCTAssertEqual(saved.count, 1)
    XCTAssertEqual(saved.first?.0, id)
    XCTAssertEqual(saved.first?.1, true)
    XCTAssertEqual(counter.value, 1)
  }

  func testTwoVoicesInOneFileAreRefusedAndNothingIsSaved() async {
    let saver = Saver()
    let counter = Counter()
    let model = make(saver, counter: counter)
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("two.wav"))
    await model.importFiles(consented: true)
    XCTAssertEqual(
      results(model).map(\.outcome),
      [.refused(VoiceSampleImportModel.message(for: .severalVoices))])
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
    XCTAssertEqual(counter.value, 0)
  }

  func testEachFileGetsItsOwnResultAndOnlyGoodOnesAreSaved() async {
    let saver = Saver()
    let model = make(saver)
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("one.wav", "two.wav", "short.wav", "broken.wav", "again.wav"))
    await model.importFiles(consented: true)
    let list = results(model)
    XCTAssertEqual(
      list.map(\.name), ["one.wav", "two.wav", "short.wav", "broken.wav", "again.wav"])
    XCTAssertEqual(list.map { $0.outcome == .saved }, [true, false, false, false, true])
    XCTAssertEqual(saver.saved.withLock { $0.count }, 2)
  }

  func testSameSoundGivesOneVectorThatTheAnalyzerGivesDirectly() async throws {
    let saver = Saver()
    let model = make(saver)
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("one.wav", "copy.wav"))
    await model.importFiles(consented: true)
    let vectors = saver.saved.withLock { $0.map(\.2) }
    XCTAssertEqual(vectors.count, 2)
    XCTAssertEqual(vectors[0], vectors[1])
    let direct = try Self.analyzer().analyze(samples: try Reader().samples(at: urls("one.wav")[0]))
    guard case .accepted(let sample) = direct.verdict else {
      return XCTFail("The direct check refused")
    }
    XCTAssertEqual(vectors[0], sample.vector)
  }

  func testFileOf90SecondsUsesTheFirst60SecondsAndSaysSo() async {
    let saver = Saver()
    let model = make(saver)
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("long.wav", "one.wav"))
    await model.importFiles(consented: true)
    let list = results(model)
    XCTAssertEqual(list.map(\.outcome), [.saved, .saved])
    XCTAssertEqual(list[0].note, L10n.text("people.import-first-60-seconds"))
    XCTAssertNil(list[1].note)
  }

  func testLongSpeechIsCutAtSixtySecondsAfterTheVad() throws {
    let rate = VoiceSampleAudio.sampleRate
    let verdict = try Self.analyzer().analyze(
      samples: try Reader().samples(at: urls("long.wav")[0]))
    XCTAssertTrue(verdict.speechTrimmed)
    guard case .accepted(let sample) = verdict.verdict else { return XCTFail("The check refused") }
    XCTAssertEqual(sample.netSpeechSeconds, 60, accuracy: 0.001)
    let cut = VoiceSampleAnalyzer.firstSpeech(
      [0..<(40 * rate), (50 * rate)..<(80 * rate)], seconds: 60)
    XCTAssertEqual(cut.segments, [0..<(40 * rate), (50 * rate)..<(70 * rate)])
    XCTAssertTrue(cut.trimmed)
    let whole = VoiceSampleAnalyzer.firstSpeech([0..<(10 * rate)], seconds: 60)
    XCTAssertEqual(whole.segments, [0..<(10 * rate)])
    XCTAssertFalse(whole.trimmed)
  }

  func testMissingModelsGiveAMessageThatPointsToTheModelsScreen() async {
    let model = VoiceSampleImportModel(
      saver: Saver(), reader: Reader(), makeAnalyzer: { throw VoiceSampleError.modelsMissing },
      onSaved: {})
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("one.wav"))
    await model.importFiles(consented: true)
    XCTAssertEqual(model.phase, .failed(L10n.text("people.error-enroll-models")))
    XCTAssertTrue(model.needsModels)
    model.close()
    XCTAssertFalse(model.needsModels)
  }

  func testLiveAnalyzerWithoutModelFilesSaysModelsAreMissing() {
    let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    XCTAssertThrowsError(try VoiceSampleAnalyzer.live(directory: empty)) {
      XCTAssertEqual($0 as? VoiceSampleError, .modelsMissing)
    }
  }

  func testCloseLeavesNoFilesAndNoPerson() async {
    let model = make(Saver())
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose(urls("one.wav"))
    model.close()
    XCTAssertEqual(model.phase, .idle)
    XCTAssertTrue(model.files.isEmpty)
    XCTAssertNil(model.person)
  }

  func testEveryRefusalHasAUserText() {
    for code in VoiceEnrollmentGate.Refusal.allCases {
      XCTAssertFalse(VoiceSampleImportModel.message(for: code).isEmpty)
    }
  }

  func testRangeCropsWithoutIncludingSamplesPastSelectedEnd() throws {
    let source = VoiceSampleSource(samples: [0.1, 0.2, 0.3, 0.4])
    let selection = try VoiceSampleRange(start: 1.0 / 16_000, end: 3.0 / 16_000)
    XCTAssertEqual(try selection.select(from: source).allSamples(), [0.2, 0.3])
  }

  func testInvalidAndOutOfFileRangesDoNotSave() async {
    let saver = Saver()
    let model = make(saver)
    let file = urls("one.wav")[0]
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose([file])
    model.setRange(.init(start: "5", end: "2"), for: file)
    XCTAssertFalse(model.canImport)
    await model.importFiles(consented: true)
    XCTAssertEqual(model.phase, .choosing)
    model.setRange(.init(start: "5", end: "15"), for: file)
    XCTAssertTrue(model.canImport)
    await model.importFiles(consented: true)
    XCTAssertEqual(results(model).map(\.outcome), [.refused(L10n.text("people.range-invalid"))])
    XCTAssertTrue(saver.saved.withLock { $0.isEmpty })
  }

  func testRangeDraftIsClearedWhenSelectionIsCancelled() {
    let model = make(Saver())
    let file = urls("one.wav")[0]
    model.begin(person: UUID(), name: "Anna", isSelf: false)
    model.choose([file])
    model.setRange(.init(start: "0", end: "9"), for: file)
    model.close()
    XCTAssertTrue(model.ranges.isEmpty)
  }

}
