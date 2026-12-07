import DictCore
import DictStorage
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@MainActor
final class VoiceSampleRawParityTests: IsolatedTestCase {
  private final class Saver: VoiceSampleSaving, Sendable {
    let vectors = Mutex<[[Float]]>([])
    func save(
      _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
      source: SampleSource
    ) throws { vectors.withLock { $0.append(accepted.vector) } }
  }

  func testImportScreenAndBenchCLIAgreeOnTheSameFiles() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let list = environment["VOICE_RAW_PARITY_LIST"],
      let results = environment["VOICE_RAW_PARITY_RESULTS"]
    else { throw XCTSkip("set VOICE_RAW_PARITY_LIST and VOICE_RAW_PARITY_RESULTS") }
    let key = "\(VoiceEnrollmentGate.Settings().minimumKeptSpeechShare)"
    let paths = try String(contentsOfFile: list, encoding: .utf8)
      .split(separator: "\n").map(String.init)
    var expected: [String: [String: Any]] = [:]
    for line in try String(contentsOfFile: results, encoding: .utf8).split(separator: "\n") {
      let row = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      expected[try XCTUnwrap(row["file"] as? String)] = row
    }
    let saver = Saver()
    let model = VoiceSampleImportModel(
      saver: saver, makeAnalyzer: { try VoiceSampleAnalyzer.live() }, onSaved: {})
    model.begin(person: UUID(), name: "Test", isSelf: false)
    model.choose(paths.map { URL(fileURLWithPath: $0) })
    await model.importFiles(consented: true)
    guard case .done(let outcomes) = model.phase else { return XCTFail("\(model.phase)") }
    XCTAssertEqual(outcomes.count, paths.count)
    var different = 0
    var savedIndex = 0
    var vectors = saver.vectors.withLock { $0 }
    for (path, outcome) in zip(paths, outcomes) {
      let name = URL(fileURLWithPath: path).lastPathComponent
      let row = try XCTUnwrap(expected[name], "no CLI result for a file")
      let entry = (row["results"] as? [String: Any])?[key] as? [String: Any]
      let verdict = entry?["verdict"] as? String
      switch outcome.outcome {
      case .saved:
        let vector = vectors[savedIndex]
        savedIndex += 1
        let other = (entry?["vector"] as? [Double]) ?? []
        let cosine = zip(vector, other).reduce(0.0) { $0 + Double($1.0) * $1.1 }
        if verdict != "accepted" || other.count != vector.count || cosine < 0.99999 {
          different += 1
        }
      case .refused:
        if outcome.refusal?.rawValue != verdict { different += 1 }
      }
    }
    vectors.removeAll()
    print("RAW_PARITY files=\(paths.count) different=\(different)")
    XCTAssertEqual(different, 0)
  }
}
