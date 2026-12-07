import XCTest

@testable import DictCore

final class MeetingAudioBufferTests: XCTestCase {
  func testThreeHoursDrainWithBoundedMemoryAndAbsoluteTimeline() throws {
    var buffer = MeetingAudioBuffer()
    var processed = 0.0
    for second in 0..<10_800 {
      try buffer.append([Float](repeating: 0.1, count: 16_000), at: Double(second))
      while let batch = buffer.take(final: false) {
        XCTAssertEqual(
          batch.offset + Double(batch.window.keep.lowerBound) / 16_000, processed, accuracy: 0.001)
        processed = batch.offset + Double(batch.window.keep.upperBound) / 16_000
      }
      XCTAssertLessThan(buffer.count, 400_000)
    }
    while let batch = buffer.take(final: true) {
      processed = batch.offset + Double(batch.window.keep.upperBound) / 16_000
    }
    XCTAssertEqual(processed, 10_800, accuracy: 0.001)
  }
  func testLateStartAndGapKeepSessionTimesOnATimelineFromZero() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([Float](repeating: 1, count: 16_000), at: 50)
    try buffer.append([Float](repeating: 2, count: 16_000), at: 53)
    var all: [Float] = []
    var first: (offset: Double, lower: Int)?
    while let batch = buffer.take(final: true) {
      if first == nil { first = (batch.offset, batch.window.keep.lowerBound) }
      all += batch.samples[(batch.window.keep.lowerBound - batch.window.read.lowerBound)...]
        .prefix(batch.window.keep.count)
    }
    XCTAssertEqual(first?.offset, 0)
    XCTAssertEqual(first?.lower, 0)
    XCTAssertEqual(all.count, 54 * 16_000)
    XCTAssertEqual(all[50 * 16_000], 1)
    XCTAssertEqual(all[52 * 16_000 + 5], 0)
    XCTAssertEqual(all[53 * 16_000], 2)
  }
  func testFirstBufferAtFortyThreeHundredthsStartsTheFirstWindowAtZero() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([Float](repeating: 1, count: 16_000 * 20), at: 0.43)
    let batch = try XCTUnwrap(buffer.take(final: false))
    XCTAssertEqual(batch.window.keep.lowerBound, 0)
    XCTAssertEqual(batch.offset, 0)
    XCTAssertEqual(batch.samples[6_879], 0)
    XCTAssertEqual(batch.samples[6_880], 1)
  }
  func testSmallOverlapIsDroppedAndAClockJumpBackKeepsTheAudio() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([Float](repeating: 1, count: 16_000), at: 0)
    try buffer.append([Float](repeating: 2, count: 16_000), at: 1 - 100.0 / 16_000)
    XCTAssertEqual(buffer.count, 32_000 - 100)
    XCTAssertEqual(buffer.rewinds, 0)
    try buffer.append([Float](repeating: 3, count: 16_000), at: 0.5)
    XCTAssertEqual(buffer.count, 32_000 - 100 + 16_000)
    XCTAssertEqual(buffer.rewinds, 1)
  }
  func testBacklogFailsInsteadOfGrowingOrSilentlyDropping() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([Float](repeating: 0, count: MeetingAudioBuffer.capacity), at: 0)
    XCTAssertThrowsError(try buffer.append([1], at: 120))
    XCTAssertEqual(buffer.count, MeetingAudioBuffer.capacity)
  }

  func testLateStartAndGapLongerThanTheQueueLimitAreSilenceRanges() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([Float](repeating: 1, count: 100), at: 130)
    try buffer.append([Float](repeating: 2, count: 100), at: 260)
    XCTAssertEqual(buffer.count, 260 * 16_000 + 100)
    var processed = 0
    var seen: [Float] = []
    while let batch = buffer.take(final: false) {
      processed = batch.window.keep.upperBound + Int(batch.offset * 16_000)
      seen += batch.samples.filter { $0 != 0 }
    }
    while let batch = buffer.take(final: true) {
      processed = batch.window.keep.upperBound + Int(batch.offset * 16_000)
      seen += batch.samples.filter { $0 != 0 }
    }
    XCTAssertEqual(processed, 260 * 16_000 + 100)
    XCTAssertTrue(seen.contains(1))
    XCTAssertTrue(seen.contains(2))
  }

  func testRealBacklogStillFailsAfterALongGap() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([1], at: 500)
    try buffer.append(
      [Float](repeating: 1, count: MeetingAudioBuffer.capacity - 1), at: 500 + 1.0 / 16_000)
    XCTAssertThrowsError(try buffer.append([1], at: 260))
  }

  func testBufferStopsAtTheSharedLimitAndKeepsTheSamplesBeforeIt() throws {
    var buffer = MeetingAudioBuffer()
    let edge = Double(MeetingTimeline.maximumSamples - 4_000) / 16_000
    try buffer.append([Float](repeating: 1, count: 16_000), at: edge)
    XCTAssertEqual(buffer.count, MeetingTimeline.maximumSamples)
    try buffer.append([Float](repeating: 2, count: 100), at: edge + 1)
    XCTAssertEqual(buffer.count, MeetingTimeline.maximumSamples)
  }
}

final class MeetingAudioBufferPeekTests: XCTestCase {
  func testPeekTailIsTheWindowTheFinalTakeWouldBuildAndChangesNothing() throws {
    var buffer = MeetingAudioBuffer()
    let audio = (0..<(7 * 16_000)).map { Float($0 % 977) / 977 }
    try buffer.append(audio, at: 0)
    let before = buffer.count
    let peeked = try XCTUnwrap(buffer.peekTail())
    XCTAssertEqual(buffer.count, before)
    let taken = try XCTUnwrap(buffer.take(final: true))
    XCTAssertEqual(peeked.window, taken.window)
    XCTAssertEqual(peeked.samples, taken.samples)
    XCTAssertEqual(peeked.offset, taken.offset)
  }

  func testPeekTailCutsWaitingAudioToTheLastChunk() throws {
    var buffer = MeetingAudioBuffer()
    try buffer.append([Float](repeating: 0.1, count: 11 * 16_000), at: 0)
    let peeked = try XCTUnwrap(buffer.peekTail())
    XCTAssertEqual(peeked.window.keep, (11 * 16_000 - AudioWindow.chunkSamples)..<(11 * 16_000))
    XCTAssertEqual(peeked.samples.count, 11 * 16_000)
  }

  func testPeekTailIsNilWhenNothingIsWaiting() throws {
    var buffer = MeetingAudioBuffer()
    XCTAssertNil(buffer.peekTail())
    try buffer.append([Float](repeating: 0.1, count: 16_000), at: 0)
    _ = buffer.take(final: true)
    XCTAssertNil(buffer.peekTail())
  }

  func testPeekTailOfALongDictationReadsOnlyTheLastSeconds() throws {
    var buffer = MeetingAudioBuffer()
    var longest = 0
    for second in 0..<10_800 {
      try buffer.append([Float](repeating: 0.1, count: 16_000), at: Double(second))
      if second < 100 { _ = buffer.take(final: false) }
      if second % 60 == 59, let peeked = buffer.peekTail() {
        longest = max(longest, peeked.samples.count)
        XCTAssertLessThanOrEqual(peeked.window.keep.count, AudioWindow.chunkSamples)
        XCTAssertLessThanOrEqual(
          peeked.samples.count, AudioWindow.chunkSamples + 2 * AudioWindow.contextSamples)
      }
      if second >= 100 && second % 7 == 0 { _ = buffer.take(final: false) }
    }
    XCTAssertGreaterThan(longest, 0)
  }
}
