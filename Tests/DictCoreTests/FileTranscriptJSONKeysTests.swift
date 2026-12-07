import XCTest

@testable import DictCore

final class FileTranscriptJSONKeysTests: XCTestCase {
  func testExportedJSONHasExactlyTheReviewedKeys() throws {
    var transcript = FileTranscript(source: "Source", duration: 3)
    transcript.startedAt = Date(timeIntervalSince1970: 1)
    transcript.processedUntil = 3
    transcript.complete = true
    transcript.interrupted = false
    transcript.speakerRecognitionEnabled = true
    transcript.diarizationMethod = "method"
    transcript.asrWarnings = ["warning"]
    transcript.speakerNames = ["1": "Typed"]
    transcript.speakerNameSuggestions = ["1": "Suggested"]
    transcript.audioFile = "private.m4a"
    transcript.audioFileInProgress = "private-progress.m4a"
    transcript.recognition = SavedRecognition(
      segments: [], audit: nil, models: [:], hardware: .init(model: "m", macos: "os", ramBytes: 1),
      codeSha: "sha", codeDirty: false)
    transcript.segments = [
      TranscriptSegment(start: 0, end: 1, text: "Text", speakerID: "1", channel: "system")
    ]
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: transcript.json()) as? [String: Any])
    XCTAssertEqual(
      Set(object.keys),
      [
        "source", "duration", "startedAt", "processedUntil", "complete", "interrupted",
        "speakerRecognitionEnabled", "diarizationMethod", "asrWarnings", "speakerNames",
        "speakerNameSuggestions", "segments", "timestampBasis", "timestampPrecision",
      ])
    let segment = try XCTUnwrap((object["segments"] as? [[String: Any]])?.first)
    XCTAssertEqual(Set(segment.keys), ["start", "end", "text", "speakerID", "channel"])
  }
}
