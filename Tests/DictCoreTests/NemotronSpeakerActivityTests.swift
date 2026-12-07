import XCTest

@testable import DictCore

final class NemotronSpeakerActivityTests: XCTestCase {
  func testMaintainsSpeakerAcrossChunks() throws {
    var value = NemotronSpeakerActivity(
      speakerSlots: 2, threshold: 0.5,
      minimumTurnSeconds: 0.02)
    try value.append(probabilities: [0.8, 0, 0.9, 0], frames: 2)
    try value.append(probabilities: [0.9, 0, 0, 0], frames: 2)
    XCTAssertEqual(value.frameCount, 4)
    XCTAssertEqual(value.snapshot().count, 1)
    XCTAssertEqual(value.snapshot()[0].id, "S1")
    XCTAssertEqual(value.snapshot()[0].start, 0, accuracy: 0.00001)
    XCTAssertEqual(value.snapshot()[0].end, 0.03, accuracy: 0.00001)
  }

  func testOverlappingSpeakersProduceTwoTurns() throws {
    var value = NemotronSpeakerActivity(
      speakerSlots: 2,
      minimumTurnSeconds: 0.01)
    try value.append(probabilities: [0.8, 0.8, 0.8, 0.8, 0, 0], frames: 3)
    XCTAssertEqual(Set(value.snapshot().map(\.id)), Set(["S1", "S2"]))
  }

  func testShortNoiseIsDiscarded() throws {
    var value = NemotronSpeakerActivity(speakerSlots: 2)
    try value.append(probabilities: [0.8, 0, 0, 0], frames: 2)
    value.finish()
    XCTAssertTrue(value.snapshot().isEmpty)
  }

  func testFlushesActiveTail() throws {
    var value = NemotronSpeakerActivity(
      speakerSlots: 1,
      minimumTurnSeconds: 0.02)
    try value.append(probabilities: [1, 1, 1], frames: 3)
    XCTAssertEqual(value.snapshot().count, 1)
    value.finish()
    XCTAssertEqual(value.snapshot().count, 1)
    XCTAssertEqual(value.snapshot()[0].end, 0.03, accuracy: 0.00001)
  }

  func testInvalidChunkRejectedWithoutAdvancingFrames() throws {
    var value = NemotronSpeakerActivity(speakerSlots: 2)
    XCTAssertThrowsError(try value.append(probabilities: [1], frames: 1))
    XCTAssertThrowsError(try value.append(probabilities: [.nan, 1], frames: 1))
    XCTAssertEqual(value.frameCount, 0)
  }

  func testTheFileAndTheMeetingPathTakeTheSameTurnsAtTheTwelveFrameBoundary() throws {
    for active in [11, 12, 13] {
      let slots = 2
      var probabilities: [Float] = []
      for frame in 0..<30 {
        probabilities += [frame >= 5 && frame < 5 + active ? 0.9 : 0.1, 0.1]
      }
      let whole = try NemotronSpeakerActivity.turns(
        probabilities: probabilities, frames: 30, speakerSlots: slots)
      var streamed = NemotronSpeakerActivity(speakerSlots: slots)
      for first in stride(from: 0, to: 30, by: 7) {
        let count = min(7, 30 - first)
        try streamed.append(
          probabilities: Array(probabilities[(first * slots)..<((first + count) * slots)]),
          frames: count)
      }
      streamed.finish()
      XCTAssertEqual(whole.map(\.id), streamed.snapshot().map(\.id), "\(active) frames")
      XCTAssertEqual(whole.map(\.start), streamed.snapshot().map(\.start), "\(active) frames")
      XCTAssertEqual(whole.map(\.end), streamed.snapshot().map(\.end), "\(active) frames")
      XCTAssertEqual(whole.count, active >= 12 ? 1 : 0, "\(active) frames")
    }
  }

  func testAProbabilityOfExactlyTheThresholdIsNotActive() throws {
    let turns = try NemotronSpeakerActivity.turns(
      probabilities: [Float](repeating: 0.5, count: 20), frames: 20, speakerSlots: 1)
    XCTAssertTrue(turns.isEmpty)
    let above = try NemotronSpeakerActivity.turns(
      probabilities: [Float](repeating: 0.5001, count: 20), frames: 20, speakerSlots: 1)
    XCTAssertEqual(above.count, 1)
  }
}
