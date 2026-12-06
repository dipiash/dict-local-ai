import DictCore
import DictSpeakerEmbedding
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

final class VoiceSampleStreamingTests: IsolatedTestCase {
  private let rate = VoiceSampleAudio.sampleRate

  private struct LoudIsSpeech: SileroFrameModel, Sendable {
    func predict(input: [Float], state: SileroVadState) throws -> (
      probability: Float, state: SileroVadState
    ) {
      let frame = input.suffix(SileroSpeechStream.frameSamples)
      return (frame.reduce(0) { $0 + abs($1) } / Float(frame.count) > 0.05 ? 1 : 0, state)
    }
  }

  private struct Embedder: SpeakerWindowEmbedding {
    var modelName: String { "fake" }
    func embeddings(samples: [Float], windows: [SpeakerTurnRefiner.Window]) throws -> [[Float]] {
      windows.map { [1, samples[Int(($0.start * 16_000).rounded())], 0, 0] }
    }
  }

  private func analyzer() -> VoiceSampleAnalyzer {
    VoiceSampleAnalyzer(
      gate: VoiceEnrollmentGate(modelID: VoiceProfileModel.id, dimension: 4),
      frameModel: LoudIsSpeech(), embedder: Embedder())
  }

  private final class Served: Sendable {
    private let reads = Mutex<[Int]>([])
    func open() { reads.withLock { $0.append(0) } }
    func add(_ count: Int) { reads.withLock { $0[$0.count - 1] += count } }
    var values: [Int] { reads.withLock { $0 } }
  }

  private func source(
    _ runs: [(seconds: Int, value: Float)], block: Int = 16_000, served: Served? = nil
  ) -> VoiceSampleSource {
    VoiceSampleSource(open: {
      served?.open()
      var run = 0
      var left = runs.first.map { $0.seconds * 16_000 } ?? 0
      return {
        while left == 0 && run + 1 < runs.count {
          run += 1
          left = runs[run].seconds * 16_000
        }
        let count = min(block, left)
        left -= count
        served?.add(count)
        return [Float](repeating: count == 0 ? 0 : runs[run].value, count: count)
      }
    })
  }

  func testSpeechAfterFifteenMinutesOfSilenceIsFoundAndReadingStopsAtTheLimit() throws {
    let served = Served()
    let result = try analyzer().analyze(
      source: source([(900, 0), (300, 0.1)], served: served))
    guard case .accepted(let sample) = result.verdict else { return XCTFail("refused") }
    XCTAssertTrue(result.speechTrimmed)
    XCTAssertEqual(sample.netSpeechSeconds, 60, accuracy: 0.1)
    let reads = served.values
    XCTAssertEqual(reads.count, 2)
    XCTAssertLessThan(reads[0], (900 + 60 + 5) * rate)
    XCTAssertLessThan(reads[1], (900 + 60 + 1) * rate)
    XCTAssertGreaterThan(reads[1], (900 + 59) * rate)
  }

  func testBlockSizeDoesNotChangeTheResult() throws {
    let runs: [(seconds: Int, value: Float)] = [(3, 0), (20, 0.1), (2, 0), (20, 0.1)]
    let whole = try analyzer().analyze(source: source(runs))
    let odd = try analyzer().analyze(source: source(runs, block: 7_777))
    XCTAssertEqual(whole.segments, odd.segments)
    XCTAssertEqual(whole.windowStarts, odd.windowStarts)
    XCTAssertFalse(whole.windowStarts.isEmpty)
    guard case .accepted(let a) = whole.verdict, case .accepted(let b) = odd.verdict else {
      return XCTFail("refused")
    }
    XCTAssertEqual(a.vector, b.vector)
    let direct = try analyzer().analyze(samples: try source(runs).allSamples())
    XCTAssertEqual(direct.segments, whole.segments)
  }

  func testClippedMinuteAfterTheCutDoesNotChangeTheVerdict() throws {
    let clean = try analyzer().analyze(source: source([(70, 0.1)]))
    let withTail = try analyzer().analyze(source: source([(70, 0.1), (60, 1.0)]))
    guard case .accepted(let a) = clean.verdict, case .accepted(let b) = withTail.verdict else {
      return XCTFail("The clipped tail changed the verdict: \(withTail.verdict)")
    }
    XCTAssertEqual(a.vector, b.vector)
    XCTAssertEqual(clean.segments, withTail.segments)
    XCTAssertEqual(clean.windowStarts, withTail.windowStarts)
  }

  func testLongSilenceBeforeSpeechKeepsWindowsAtTheirPositions() throws {
    let result = try analyzer().analyze(source: source([(600, 0), (30, 0.1)]))
    XCTAssertGreaterThanOrEqual(result.windowStarts.first ?? 0, 600 * rate - 2 * rate)
    let samples = try source([(600, 0), (30, 0.1)]).allSamples()
    let direct = try analyzer().analyze(samples: samples)
    XCTAssertEqual(direct.windowStarts, result.windowStarts)
  }
}
