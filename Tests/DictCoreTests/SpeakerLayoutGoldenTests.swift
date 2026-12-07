import XCTest

@testable import DictCore

final class SpeakerLayoutGoldenTests: XCTestCase {
  func testTheHashOfAKnownLayoutIsStable() {
    let segments = [
      TranscriptSegment(start: 0, end: 1.5, text: "a", speakerID: "S1"),
      TranscriptSegment(start: 1.5, end: 3.0, text: "b", speakerID: "S2"),
      TranscriptSegment(start: 3.0, end: 4.2, text: "c", speakerID: "S1"),
      TranscriptSegment(start: 4.2, end: 5, text: "d", speakerID: nil),
    ]
    XCTAssertEqual(SpeakerLayout.hash(of: segments), "a7f9edb5a3d39a2c")
  }
}
