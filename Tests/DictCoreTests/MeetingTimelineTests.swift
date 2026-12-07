import XCTest

@testable import DictCore

final class MeetingTimelineTests: XCTestCase {
  func testFirstBufferAtZeroPlacesNothingBefore() {
    var timeline = MeetingTimeline()
    XCTAssertEqual(
      timeline.place(count: 100, at: 0), .init(pad: 0, drop: 0, keep: 100))
    XCTAssertEqual(timeline.length, 100)
  }

  func testLateStartBecomesLeadingSilence() {
    var timeline = MeetingTimeline()
    XCTAssertEqual(
      timeline.place(count: 100, at: 0.43), .init(pad: 6_880, drop: 0, keep: 100))
    XCTAssertEqual(timeline.length, 6_980)
  }

  func testGapBecomesSilence() {
    var timeline = MeetingTimeline()
    _ = timeline.place(count: 16_000, at: 0)
    XCTAssertEqual(
      timeline.place(count: 16_000, at: 2), .init(pad: 16_000, drop: 0, keep: 16_000))
    XCTAssertEqual(timeline.length, 48_000)
  }

  func testSmallOverlapOfResamplingIsDroppedAndAHugeOneKeepsTheAudio() {
    var timeline = MeetingTimeline()
    _ = timeline.place(count: 16_000, at: 0)
    XCTAssertEqual(
      timeline.place(count: 16_000, at: 1 - 160.0 / 16_000), .init(pad: 0, drop: 160, keep: 15_840))
    XCTAssertEqual(
      timeline.place(count: 16_000, at: 1.5),
      .init(pad: 0, drop: 0, keep: 16_000, rewound: 7_840))
    XCTAssertEqual(timeline.place(count: 16_000, at: 2.5), .init(pad: 0, drop: 0, keep: 16_000))
    XCTAssertEqual(timeline.length, 63_840)
  }

  func testOneWrongStampDoesNotShiftTheAudioAfterIt() {
    var timeline = MeetingTimeline()
    XCTAssertEqual(timeline.place(count: 16_000, at: 0), .init(pad: 0, drop: 0, keep: 16_000))
    XCTAssertEqual(
      timeline.place(count: 16_000, at: 0.5), .init(pad: 0, drop: 0, keep: 16_000, rewound: 8_000))
    XCTAssertEqual(timeline.place(count: 16_000, at: 2), .init(pad: 0, drop: 0, keep: 16_000))
    XCTAssertEqual(timeline.length, 48_000)
  }

  func testRepeatedTimestampsDoNotLoseBuffers() {
    var timeline = MeetingTimeline()
    for _ in 0..<5 { _ = timeline.place(count: 1_000, at: 3) }
    XCTAssertEqual(timeline.length, 3 * 16_000 + 5 * 1_000)
  }

  func testTheLimitIsOneConstantInSamples() {
    XCTAssertEqual(MeetingTimeline.maximumSamples, 3 * 3_600 * 16_000)
    var timeline = MeetingTimeline()
    let edge = Double(MeetingTimeline.maximumSamples - 10) / 16_000
    XCTAssertEqual(
      timeline.place(count: 50, at: edge),
      .init(pad: MeetingTimeline.maximumSamples - 10, drop: 0, keep: 10))
    XCTAssertEqual(timeline.length, MeetingTimeline.maximumSamples)
  }

  func testOverlapOfAWholeSmallBufferKeepsNothing() {
    var timeline = MeetingTimeline()
    _ = timeline.place(count: 16_000, at: 0)
    XCTAssertEqual(
      timeline.place(count: 100, at: 1 - 100.0 / 16_000), .init(pad: 0, drop: 100, keep: 0))
  }

  func testGapBeyondTheLimitIsFilledUpToTheLimitAndTheRestSkipped() {
    var timeline = MeetingTimeline(gapLimit: 100)
    XCTAssertEqual(
      timeline.place(count: 10, at: 1_000.0 / 16_000), .init(pad: 100, drop: 0, keep: 10))
    XCTAssertEqual(
      timeline.place(count: 10, at: 1_010.0 / 16_000), .init(pad: 0, drop: 0, keep: 10))
  }

  func testTimelineStopsAtTheLimit() {
    var timeline = MeetingTimeline(limit: 16_000)
    XCTAssertEqual(timeline.place(count: 20_000, at: 0), .init(pad: 0, drop: 0, keep: 16_000))
    XCTAssertEqual(timeline.place(count: 10, at: 1), .init(pad: 0, drop: 0, keep: 0))
    XCTAssertEqual(timeline.place(count: 10, at: 5), .init(pad: 0, drop: 0, keep: 0))
  }

  func testInvalidTimeOrEmptyInputPlacesNothing() {
    var timeline = MeetingTimeline()
    XCTAssertEqual(timeline.place(count: 10, at: .nan), .init(pad: 0, drop: 0, keep: 0))
    XCTAssertEqual(timeline.place(count: 0, at: 5), .init(pad: 0, drop: 0, keep: 0))
    XCTAssertEqual(timeline.length, 0)
  }
}

final class PCM16Tests: XCTestCase {
  func testRoundTripKeepsOnlySixteenBitValuesAndIsStable() {
    let input: [Float] = [0, 0.3, -0.3, 1, -1, 1.5, -1.5, 1 / 3, 40_000.4 / 32_768]
    let output = PCM16.roundTrip(input)
    for value in output { XCTAssertEqual(value * 32_768, (value * 32_768).rounded()) }
    XCTAssertEqual(output[3], 32_767 / 32_768)
    XCTAssertEqual(output[4], -1)
    XCTAssertEqual(PCM16.roundTrip(output), output)
  }
}
