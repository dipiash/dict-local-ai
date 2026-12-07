import XCTest

@testable import DictCore

final class MicrophonePlaybackTests: XCTestCase {
  private func mic(_ start: Double, _ end: Double, speaker: String = "me") -> TranscriptSegment {
    TranscriptSegment(
      start: start, end: end, text: "x", speakerID: speaker, channel: OwnVoice.channel)
  }

  private func system(_ start: Double, _ end: Double) -> TranscriptSegment {
    TranscriptSegment(start: start, end: end, text: "x", speakerID: "1", channel: "system")
  }

  private func assertIntervals(
    _ actual: [ClosedRange<Double>], _ expected: [[Double]], line: UInt = #line
  ) {
    XCTAssertEqual(actual.count, expected.count, line: line)
    for (interval, pair) in zip(actual, expected) {
      XCTAssertEqual(interval.lowerBound, pair[0], accuracy: 1e-9, line: line)
      XCTAssertEqual(interval.upperBound, pair[1], accuracy: 1e-9, line: line)
    }
  }

  func testNoMicrophoneSegmentsGiveNoIntervals() {
    XCTAssertEqual(MicrophonePlayback.intervals(segments: [], duration: 60), [])
    XCTAssertEqual(MicrophonePlayback.intervals(segments: [system(5, 9)], duration: 60), [])
  }

  func testEachSegmentGetsTheMarginOnBothSides() {
    let result = MicrophonePlayback.intervals(segments: [mic(10, 12)], duration: 60)
    assertIntervals(result, [[9.7, 12.3]])
  }

  func testSystemSegmentsAreIgnoredNextToMicrophoneOnes() {
    let result = MicrophonePlayback.intervals(
      segments: [system(0, 50), mic(10, 12)], duration: 60)
    assertIntervals(result, [[9.7, 12.3]])
  }

  func testMeLabelMicSlotAndProvisionalLabelAllCount() {
    let result = MicrophonePlayback.intervals(
      segments: [
        mic(10, 11, speaker: "me"), mic(20, 21, speaker: "mic-2"),
        mic(30, 31, speaker: OwnVoice.provisionalID),
      ], duration: 60)
    XCTAssertEqual(result.count, 3)
  }

  func testAnExplicitSystemChannelWinsOverAMicrophoneLabel() {
    let odd = TranscriptSegment(
      start: 10, end: 12, text: "x", speakerID: "mic-1", channel: "system")
    XCTAssertEqual(MicrophonePlayback.intervals(segments: [odd], duration: 60), [])
  }

  func testRecordWithoutChannelIsRecognizedByTheSpeakerLabel() {
    let old = TranscriptSegment(start: 10, end: 11, text: "x", speakerID: "me", channel: nil)
    let other = TranscriptSegment(start: 20, end: 21, text: "x", speakerID: "2", channel: nil)
    assertIntervals(
      MicrophonePlayback.intervals(segments: [old, other], duration: 60), [[9.7, 11.3]])
  }

  func testEdgesAreClippedToTheRecording() {
    let result = MicrophonePlayback.intervals(
      segments: [mic(0.1, 1), mic(58.9, 60)], duration: 59.5)
    assertIntervals(result, [[0, 1.3], [58.6, 59.5]])
  }

  func testSegmentBeyondTheEndIsDropped() {
    XCTAssertEqual(MicrophonePlayback.intervals(segments: [mic(70, 72)], duration: 60), [])
  }

  func testOverlappingIntervalsMerge() {
    let result = MicrophonePlayback.intervals(segments: [mic(10, 12), mic(11, 15)], duration: 60)
    assertIntervals(result, [[9.7, 15.3]])
  }

  func testGapSmallerThanTheMarginMerges() {
    let result = MicrophonePlayback.intervals(segments: [mic(10, 12), mic(12.8, 14)], duration: 60)
    assertIntervals(result, [[9.7, 14.3]])
  }

  func testGapLargerThanTheMarginStaysSplit() {
    let result = MicrophonePlayback.intervals(
      segments: [mic(10, 12), mic(12.95, 14)], duration: 60)
    assertIntervals(result, [[9.7, 12.3], [12.65, 14.3]])
  }

  func testUnsortedInputIsSorted() {
    let result = MicrophonePlayback.intervals(segments: [mic(30, 31), mic(10, 11)], duration: 60)
    assertIntervals(result, [[9.7, 11.3], [29.7, 31.3]])
  }

  func testEmptyAndInvalidSegmentsAreSkipped() {
    let result = MicrophonePlayback.intervals(
      segments: [mic(10, 10), mic(12, 11), mic(.nan, 5), mic(3, .infinity)], duration: 60)
    XCTAssertEqual(result, [])
  }

  func testNonPositiveDurationGivesNothing() {
    XCTAssertEqual(MicrophonePlayback.intervals(segments: [mic(1, 2)], duration: 0), [])
    XCTAssertEqual(MicrophonePlayback.intervals(segments: [mic(1, 2)], duration: .nan), [])
  }

  func testClampedCutsIntervalsToTheSoundThatExists() {
    let result = MicrophonePlayback.clamped([1...5, 6...8, 2...3], to: 3)
    XCTAssertEqual(result, [1...3, 2...3])
  }

  func testClampedWithABadDurationGivesNothing() {
    XCTAssertEqual(MicrophonePlayback.clamped([1...2], to: 0), [])
    XCTAssertEqual(MicrophonePlayback.clamped([1...2], to: .nan), [])
  }
}
