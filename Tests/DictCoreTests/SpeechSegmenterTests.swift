import XCTest

@testable import DictCore

private struct LoudnessModel: SileroFrameModel {
  func predict(input: [Float], state: SileroVadState) throws -> (
    probability: Float, state: SileroVadState
  ) {
    let peak = input.suffix(SileroSpeechStream.frameSamples).map { abs($0) }.max() ?? 0
    let probability: Float = peak == 0 ? 0 : (peak < 0.05 ? 0.3 : 0.9)
    return (probability, state)
  }
}

final class SpeechSegmenterTests: XCTestCase {
  private let official = SpeechSegmenterSettings(
    threshold: 0.5, exitThreshold: 0.35, minSpeechMs: 250, minSilenceMs: 100, padMs: 30)
  private let permissive = SpeechSegmenterSettings(
    threshold: 0.2, exitThreshold: 0.1, minSpeechMs: 60, minSilenceMs: 100, padMs: 100)

  private func frames(_ spec: [(Float, Int)]) -> [Float] {
    spec.flatMap { [Float](repeating: $0.0, count: $0.1) }
  }

  private func segments(
    _ spec: [(Float, Int)], cut: Int = 0, _ settings: SpeechSegmenterSettings
  ) -> [Range<Int>] {
    let probabilities = frames(spec)
    return SpeechSegmenter.segments(
      probabilities: probabilities, sampleCount: probabilities.count * 512 - cut,
      settings: settings)
  }

  func testDigitalSilenceHasNoSpeech() {
    XCTAssertEqual(segments([(0, 40)], official), [])
  }

  func testEmptyInputHasNoSpeech() {
    XCTAssertEqual(
      SpeechSegmenter.segments(probabilities: [], sampleCount: 0, settings: official), [])
  }

  func testPadsBothEndsOfOneBurst() {
    XCTAssertEqual(segments([(0, 10), (0.9, 20), (0, 10)], official), [4640..<15840])
    XCTAssertEqual(segments([(0, 10), (0.9, 20), (0, 10)], permissive), [3520..<16960])
  }

  func testShortPauseInsideSpeechDoesNotSplit() {
    XCTAssertEqual(
      segments([(0.9, 10), (0, 2), (0.9, 10), (0, 10)], official), [0..<11744])
  }

  func testLongerPauseSplitsAndKeepsBothSides() {
    XCTAssertEqual(
      segments([(0.9, 10), (0, 5), (0.9, 10), (0, 10)], official), [0..<5600, 7200..<13280])
  }

  func testSpeechAtTheEndIsFlushedToTheEndOfAudio() {
    XCTAssertEqual(segments([(0, 5), (0.9, 20)], official), [2080..<12800])
  }

  func testSpeechFromTheFirstFrameStartsAtZero() {
    XCTAssertEqual(segments([(0.9, 16)], official), [0..<8192])
  }

  func testLastIncompleteFrameEndsAtTheRealAudioLength() {
    XCTAssertEqual(segments([(0, 5), (0.9, 10)], cut: 300, official), [2080..<7380])
  }

  func testBlipShorterThanMinimumSpeechIsDropped() {
    XCTAssertEqual(segments([(0, 5), (0.9, 3), (0, 20)], official), [])
  }

  func testShortAnswerAboveMinimumSpeechIsKept() {
    XCTAssertEqual(segments([(0, 5), (0.9, 4), (0, 20)], permissive).count, 1)
  }

  func testProbabilityBetweenTheTwoThresholdsKeepsSpeechOpen() {
    XCTAssertEqual(
      segments([(0.9, 5), (0.4, 10), (0.9, 5), (0, 10)], official), [0..<10720])
    XCTAssertEqual(
      segments([(0.9, 5), (0.15, 10), (0.9, 5), (0, 10)], permissive), [0..<11840])
  }

  func testPaddedNeighboursShareTheGapInsteadOfOverlapping() {
    let settings = SpeechSegmenterSettings(
      threshold: 0.5, exitThreshold: 0.35, minSpeechMs: 60, minSilenceMs: 60, padMs: 100)
    XCTAssertEqual(
      segments([(0.9, 10), (0, 3), (0.9, 10), (0, 10)], settings), [0..<5888, 5888..<13376])
  }

  func testLongContinuousSpeechIsOneInterval() {
    let count = 30 * 60 * 16_000 / 512
    let result = SpeechSegmenter.segments(
      probabilities: [Float](repeating: 0.9, count: count), sampleCount: count * 512,
      settings: official)
    XCTAssertEqual(result, [0..<(count * 512)])
  }

  func testQuietSpeechAboveTheEntryThresholdIsFound() throws {
    let quiet = [Float](repeating: 0.01, count: 16_000)
    let samples =
      [Float](repeating: 0, count: 16_000) + quiet + [Float](repeating: 0, count: 16_000)
    let probabilities = try SileroSpeechStream.probabilities(for: samples, model: LoudnessModel())
    let found = SpeechSegmenter.segments(
      probabilities: probabilities, sampleCount: samples.count, settings: permissive)
    XCTAssertEqual(found.count, 1)
    XCTAssertLessThan(try XCTUnwrap(found.first).lowerBound, 16_000)
    XCTAssertGreaterThan(try XCTUnwrap(found.first).upperBound, 32_000)
  }

  func testDigitalSilenceThroughTheStreamGivesNoInterval() throws {
    let samples = [Float](repeating: 0, count: 100_000)
    let probabilities = try SileroSpeechStream.probabilities(for: samples, model: LoudnessModel())
    XCTAssertEqual(
      SpeechSegmenter.segments(
        probabilities: probabilities, sampleCount: samples.count, settings: permissive), [])
  }
}
