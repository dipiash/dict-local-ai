import DictCore
import XCTest

@testable import DictLocalAI

final class MicrophoneSpeechAudioTests: IsolatedTestCase {
  private let rate = AudioWindow.sampleRate

  func testTheStoreReturnsTheKeptAudioOfARangeAndNothingForAGap() {
    let store = SpeechAudioStore()
    store.add([Float](repeating: 0.5, count: rate)[...], at: 10)
    store.add([Float](repeating: -0.25, count: rate)[...], at: 20)
    XCTAssertEqual(store.samples(from: 10.5, to: 11.5).count, rate / 2)
    XCTAssertTrue(store.samples(from: 12, to: 19).isEmpty)
    let across = store.samples(from: 10, to: 21)
    XCTAssertEqual(across.count, 2 * rate)
    XCTAssertEqual(across[0], 0.5, accuracy: 1e-4)
    XCTAssertEqual(across[rate], -0.25, accuracy: 1e-4)
  }

  func testTheStoreHoldsTheValuesOfTheHistoryFile() {
    let store = SpeechAudioStore()
    let input: [Float] = [0.123456, -0.5, 1.5, -2]
    store.add(input[...], at: 0)
    let stored = store.samples(from: 0, to: 1)
    XCTAssertEqual(stored, PCM16.roundTrip(input))
  }

  func testTheAudioIsInAFileAndNotInMemoryAndTheFileGoesWithTheStore() throws {
    var path: URL?
    do {
      let store = SpeechAudioStore()
      store.add([Float](repeating: 0.25, count: rate)[...], at: 3)
      path = store.url
      XCTAssertEqual(store.storedSamples, rate)
      XCTAssertEqual(
        try FileManager.default.attributesOfItem(atPath: store.url.path)[.size] as? Int, 2 * rate)
      let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions]
      XCTAssertEqual(mode as? Int, 0o600)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(path).path))
  }

  func testDiscardRemovesTheFileAndTheStoreHoldsNothingAfterIt() {
    let store = SpeechAudioStore()
    store.add([Float](repeating: 0.25, count: rate)[...], at: 0)
    store.discard()
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
    XCTAssertTrue(store.samples(from: 0, to: 1).isEmpty)
    store.add([Float](repeating: 0.25, count: rate)[...], at: 1)
    XCTAssertEqual(store.chunkCount, 0)
  }

  func testManyWindowsAreReadBackByRangeAndAWindowOutOfOrderGoesToItsPlace() {
    let store = SpeechAudioStore()
    let windows = 1_200
    let length = rate / 2
    for index in 0..<windows where index != 1_000 {
      store.add(
        [Float](repeating: Float(index % 100) / 200, count: length)[...], at: Double(index) / 2)
    }
    store.add([Float](repeating: 0.45, count: length)[...], at: 500)
    XCTAssertEqual(store.chunkCount, windows)
    let middle = store.samples(from: 499.75, to: 500.75)
    XCTAssertEqual(middle.count, rate)
    XCTAssertEqual(middle[0], Float(999 % 100) / 200, accuracy: 1e-3)
    XCTAssertEqual(middle[rate / 4 + 10], 0.45, accuracy: 1e-3)
    XCTAssertEqual(middle[rate - 1], Float(1_001 % 100) / 200, accuracy: 1e-3)
    XCTAssertEqual(store.samples(from: 0, to: 0.25).count, length / 2)
    XCTAssertTrue(store.samples(from: 2_000, to: 2_001).isEmpty)
  }

  func testAFileLeftByAQuitIsRemovedButAFreshOneIsNot() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let old = directory.appendingPathComponent("dictlocalai-speech-old.pcm")
    let fresh = directory.appendingPathComponent("dictlocalai-speech-fresh.pcm")
    let other = directory.appendingPathComponent("notes.txt")
    for file in [old, fresh, other] {
      FileManager.default.createFile(atPath: file.path, contents: Data())
    }
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-7 * 3_600)], ofItemAtPath: old.path)
    _ = SpeechAudioStore(directory: directory)
    XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
  }

  func testWordsGoToTheSegmentTheyStartIn() {
    let segments = [
      TranscriptSegment(start: 0, end: 2, text: "a b", speakerID: "1", channel: "microphone"),
      TranscriptSegment(start: 5, end: 6, text: "c", speakerID: "2", channel: "microphone"),
    ]
    func word(_ text: String, _ start: Double, _ end: Double) -> DiarizationAudit.Word {
      .init(
        text: text, start: start, end: end, rawSpeaker: nil, assignedSpeaker: nil,
        supportSeconds: 0, confidence: 0, reason: "matched")
    }
    let result = MeetingRecognitionPipeline.withWords(
      segments, [word(" a", 0, 1), word(" b", 1, 2), word(" c", 5, 6)])
    XCTAssertEqual(result.map { $0.words.map(\.text) }, [[" a", " b"], [" c"]])
    XCTAssertEqual(result.map(\.speakerID), ["1", "2"])
  }

  private func aligned(microphone: Bool) -> OfflineTranscriptAligner.Result {
    var words: [(String, Double)] = [
      ("Say", 0.5), ("hello", 1.0), ("Local", 1.9), ("Reply", 2.4), ("and", 3.3), ("goodbye", 3.8),
    ]
    for index in 0..<8 { words.append(("two\(index)", 5.0 + Double(index) * 0.5)) }
    for index in 0..<8 { words.append(("one\(index)", 10.0 + Double(index) * 0.5)) }
    let tokens = words.map { RecognizedToken(time: $0.1, piece: " " + $0.0) }
    let turns = [
      SpeakerTurn(id: "1", start: 0, end: 1.4), SpeakerTurn(id: "1", start: 3.1, end: 4.4),
      SpeakerTurn(id: "2", start: 4.8, end: 9.3), SpeakerTurn(id: "1", start: 9.8, end: 14),
    ]
    return OfflineTranscriptAligner(
      settings: MeetingRecognitionPipeline.alignerSettings(microphone: microphone)
    ).detailedAlignment(tokens: tokens, turns: turns, duration: 15)
  }

  func testMicrophoneReplyBetweenEchoedPartsKeepsNoSpeakerAndTheSlotOrder() {
    let result = aligned(microphone: true)
    let own = MeetingRecognitionPipeline.withWords(
      result.segments.map {
        TranscriptSegment(
          start: $0.start, end: $0.end, text: $0.text, speakerID: $0.speakerID,
          channel: "microphone")
      }, result.words)
    let system = [
      TranscriptSegment(
        start: 0.4, end: 1.6, text: "Say hello", speakerID: "1", channel: "system"),
      TranscriptSegment(
        start: 3.2, end: 4.4, text: "and goodbye", speakerID: "1", channel: "system"),
    ]
    let kept = own.flatMap { EchoFilter.remaining(of: $0, system: system) }
    let final = MicrophoneSpeakers.assign(kept, ownerSimilarity: [:], hasOwnerSample: false)
    XCTAssertEqual(final.first?.text, "Local Reply")
    XCTAssertEqual(final.map(\.speakerID), [nil, "mic-1", "mic-2"])
  }

  func testSystemTrackStillJoinsAPieceBetweenOneSpeaker() {
    let result = aligned(microphone: false)
    XCTAssertEqual(result.segments.first { $0.text == "Local Reply" }?.speakerID, "1")
  }

  private func systemAlignment(bridge: Bool) -> OfflineTranscriptAligner.Result {
    var settings = MeetingRecognitionPipeline.alignerSettings(microphone: false)
    settings.bridgeUnnamedPieces = bridge
    let words: [(String, Double)] = [
      ("Say", 0.1), ("hello", 0.5), ("Local", 1.6), ("Reply", 2.1), ("and", 3.0),
      ("goodbye", 3.5),
    ]
    let turns = [
      SpeakerTurn(id: "1", start: 0, end: 0.9), SpeakerTurn(id: "1", start: 2.7, end: 4),
    ]
    return OfflineTranscriptAligner(settings: settings).detailedAlignment(
      tokens: words.map { RecognizedToken(time: $0.1, piece: " " + $0.0) }, turns: turns,
      duration: 6)
  }

  func testJoiningOnTheSystemTrackKeepsTheSegmentBoundaries() {
    func edges(_ result: OfflineTranscriptAligner.Result) -> [[Double]] {
      result.segments.map { [$0.start, $0.end] }
    }
    XCTAssertEqual(
      edges(systemAlignment(bridge: true)), edges(systemAlignment(bridge: false)))
    XCTAssertEqual(systemAlignment(bridge: true).segments.map(\.speakerID), ["1", "1", "1"])
  }

  func testMicrophoneReplyIsKeptWhenTheSystemTrackJoinsAPiece() {
    let system = systemAlignment(bridge: true).segments.map {
      TranscriptSegment(
        start: $0.start, end: $0.end, text: $0.text, speakerID: $0.speakerID, channel: "system")
    }
    let own = TranscriptSegment(
      start: 1.04, end: 1.2, text: "Local", speakerID: "mic", channel: "microphone",
      words: [TimedWord(text: " Local", start: 1.04, end: 1.2)])
    XCTAssertEqual(EchoFilter.remaining(of: own, system: system).map(\.text), ["Local"])
  }
}
