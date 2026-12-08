import AVFoundation
import CoreMedia
import DictCore
import XCTest

@testable import DictLocalAI

final class VideoImportTests: IsolatedTestCase {
  private func temp(_ ext: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
  }

  private func hertz(_ samples: [Float]) -> Double {
    var crossings = 0
    for index in 1..<samples.count where (samples[index - 1] < 0) != (samples[index] < 0) {
      crossings += 1
    }
    return Double(crossings) / 2 / (Double(samples.count) / Double(AudioWindow.sampleRate))
  }

  private func assertReads(_ url: URL, tone: Double, _ label: String) throws {
    let reader = try AudioFileReader(url: url)
    XCTAssertEqual(reader.duration, 3, accuracy: 0.1, label)
    let all = try reader.read(0..<reader.sampleCount, session: RecognitionSession())
    XCTAssertEqual(hertz(all), tone, accuracy: 15, label)
    let middle = try reader.read(16_000..<40_000, session: RecognitionSession())
    XCTAssertEqual(middle.count, 24_000, label)
    XCTAssertEqual(hertz(middle), tone, accuracy: 15, label)
    let streamed = try reader.sequential().read(reader.sampleCount, session: RecognitionSession())
    XCTAssertEqual(streamed.count, all.count, accuracy: 2, label)
    XCTAssertEqual(hertz(streamed), tone, accuracy: 15, label)
  }

  func testReadsTheFirstAudioTrackOfVideoWithTwoAudioTracks() throws {
    let cases: [(String, AVFileType)] = [("mp4", .mp4), ("mov", .mov), ("m4v", .m4v)]
    for (ext, type) in cases {
      let url = temp(ext)
      defer { try? FileManager.default.removeItem(at: url) }
      try VideoFixture.write(url, type: type, seconds: 3, tones: [440, 1_000])
      XCTAssertTrue(MediaAudioFile.isVideo(url))
      try assertReads(url, tone: 440, ext)
    }
  }

  func testSkipsADisabledFirstAudioTrack() throws {
    let url = temp("mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, type: .mov, seconds: 3, tones: [440, 1_000])
    try VideoFixture.disableTrack(0, in: url)
    try assertReads(url, tone: 1_000, "disabled first track")
  }

  func testVideoWithOnlyDisabledAudioHasNoSound() throws {
    let url = temp("mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, type: .mov, seconds: 2, tones: [440])
    try VideoFixture.disableTrack(0, in: url)
    XCTAssertThrowsError(try AudioFileReader(url: url)) {
      XCTAssertEqual(($0 as? AppFailure)?.key, "audio.the-video-has-no-sound")
    }
  }

  func testVideoWithoutSoundFailsWithAClearError() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 2, tones: [])
    XCTAssertThrowsError(try AudioFileReader(url: url)) {
      XCTAssertEqual(($0 as? AppFailure)?.key, "audio.the-video-has-no-sound")
    }
  }

  func testDamagedVideoFailsWithAClearError() throws {
    let url = temp("mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(repeating: 7, count: 5_000).write(to: url)
    XCTAssertThrowsError(try AudioFileReader(url: url)) {
      XCTAssertEqual(($0 as? AppFailure)?.key, "audio.could-not-read-the-video")
    }
  }

  func testCutOffAudioDataFailsInBothReadModesWithAVideoError() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 6, tones: [440], fastStart: true)
    try VideoFixture.truncate(url, keeping: 0.5)
    let reader = try AudioFileReader(url: url)
    XCTAssertEqual(reader.duration, 6, accuracy: 0.1)
    func assertVideoError(_ work: () throws -> Void) {
      XCTAssertThrowsError(try work()) {
        XCTAssertEqual(($0 as? AppFailure)?.key, "audio.could-not-read-the-video")
      }
    }
    assertVideoError {
      _ = try reader.read(0..<reader.sampleCount, session: RecognitionSession())
    }
    assertVideoError {
      let sequential = try reader.sequential()
      while !(try sequential.read(8_000, session: RecognitionSession()).isEmpty) {}
    }
  }

  func testCancellationIsNotAVideoError() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 3, tones: [440])
    let reader = try AudioFileReader(url: url)
    let session = RecognitionSession()
    session.cancel()
    XCTAssertThrowsError(try reader.read(0..<16_000, session: session)) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertThrowsError(try reader.sequential().read(16_000, session: session)) {
      XCTAssertTrue($0 is CancellationError)
    }
  }

  func testTrackWithLeadingSilenceKeepsOneTimeline() throws {
    let url = temp("mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(
      url, type: .mov, seconds: 4, tones: [440], audioOffset: 5, switchTo: 1_000)
    let reader = try AudioFileReader(url: url)
    XCTAssertEqual(reader.duration, 9, accuracy: 0.1)
    let all = try reader.read(0..<reader.sampleCount, session: RecognitionSession())
    XCTAssertEqual(all.count, reader.sampleCount, accuracy: VideoAudioStream.tolerance)
    XCTAssertEqual(all[0..<64_000].map { abs($0) }.max() ?? 1, 0, accuracy: 0.001)
    XCTAssertEqual(hertz(Array(all[88_000..<104_000])), 440, accuracy: 20)
    XCTAssertEqual(hertz(Array(all[120_000..<136_000])), 1_000, accuracy: 20)
    let late = try reader.read(120_000..<136_000, session: RecognitionSession())
    XCTAssertEqual(hertz(late), 1_000, accuracy: 20)
    let streamed = try reader.sequential().read(reader.sampleCount, session: RecognitionSession())
    XCTAssertEqual(streamed.count, all.count, accuracy: 2)
    XCTAssertEqual(hertz(Array(streamed[88_000..<104_000])), 440, accuracy: 20)
    XCTAssertEqual(hertz(Array(streamed[120_000..<136_000])), 1_000, accuracy: 20)
  }

  func testTimelineOfATrackThatStartsLateIsRelativeToItsStart() {
    let origin = CMTime(seconds: 5, preferredTimescale: 600)
    XCTAssertEqual(
      VideoAudioStream.samplePosition(
        of: CMTime(seconds: 5, preferredTimescale: 600), origin: origin), 0)
    XCTAssertEqual(
      VideoAudioStream.samplePosition(
        of: CMTime(seconds: 8, preferredTimescale: 600), origin: origin),
      48_000)
    let range = VideoAudioStream.readRange(origin: origin, start: 16_000, length: 128_000)
    XCTAssertEqual(range.start.seconds, 6, accuracy: 1e-9)
    XCTAssertEqual(range.end.seconds, 13, accuracy: 1e-9)
  }

  func testGapsAndStrayTimestampsAreHandledWithoutAllocatingTheGap() {
    let twoHours = 2 * 3_600 * 16_000
    var timeline = PCMTimeline(length: 3 * 3_600 * 16_000, position: 8_000)
    XCTAssertEqual(
      timeline.place(first: 8_000 + twoHours, count: 8_000),
      .init(skip: 0, silence: twoHours, take: 8_000))
    XCTAssertEqual(timeline.position, 16_000 + twoHours)
    XCTAssertEqual(
      timeline.place(first: 16_000 + twoHours - 100, count: 1_000),
      .init(skip: 100, silence: 0, take: 900))
    XCTAssertNil(timeline.place(first: 10, count: 100))
    XCTAssertNil(timeline.place(first: Int.max / 8, count: 100))
    XCTAssertNil(timeline.place(first: 3 * 3_600 * 16_000, count: 100))
    let before = timeline.position
    XCTAssertEqual(timeline.place(first: before, count: 5_000_000)?.take, 5_000_000)
    var end = PCMTimeline(length: 1_000, position: 900)
    XCTAssertEqual(end.place(first: 900, count: 500)?.take, 100)
    XCTAssertEqual(end.position, 1_000)
    var start = PCMTimeline(length: 1_000, position: 0)
    XCTAssertEqual(start.place(first: -40, count: 100), .init(skip: 40, silence: 0, take: 60))
    XCTAssertGreaterThan(twoHours, VideoAudioStream.silenceBlock * 1_000)
  }

  func testDurationIsCheckedBeforeItBecomesASampleCount() {
    for bad in [Double.nan, .infinity, -1, 0] {
      XCTAssertThrowsError(try VideoAudioTrack.sampleCount(duration: bad)) {
        XCTAssertEqual(($0 as? AppFailure)?.key, "audio.the-file-contains-no-audio")
      }
    }
    for long in [1e15, 1e300, Double(FileTranscript.maximumSeconds) + 1] {
      XCTAssertThrowsError(try VideoAudioTrack.sampleCount(duration: long)) {
        XCTAssertEqual(($0 as? AppFailure)?.key, "audio.choose-a-recording-no-longer")
      }
    }
    XCTAssertEqual(try VideoAudioTrack.sampleCount(duration: 2), 32_000)
  }

  func testCancelAfterAShortReadReturnsNoSamples() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 3, tones: [440])
    let sequential = try AudioFileReader(url: url).sequential()
    let session = RecognitionSession()
    XCTAssertEqual(try sequential.read(256, session: session).count, 256)
    session.cancel()
    XCTAssertThrowsError(try sequential.read(256, session: session)) {
      XCTAssertTrue($0 is CancellationError)
    }
  }

  func testShortCutOffIsAnErrorAndDecoderRoundingIsNot() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    // An audio-only container makes the byte cut independent of video encoder output.
    try VideoFixture.write(url, seconds: 10, tones: [440], video: false, fastStart: true)
    try VideoFixture.truncate(url, keeping: 0.9)
    let reader = try AudioFileReader(url: url)
    XCTAssertThrowsError(try reader.read(0..<reader.sampleCount, session: RecognitionSession())) {
      XCTAssertEqual(($0 as? AppFailure)?.key, "audio.could-not-read-the-video")
    }
    for rate in [8_000.0, 22_050, 44_100, 48_000] {
      let whole = temp("m4v")
      defer { try? FileManager.default.removeItem(at: whole) }
      try VideoFixture.write(whole, type: .m4v, seconds: 3, tones: [440], rate: rate)
      let source = try AudioFileReader(url: whole)
      let samples = try source.read(0..<source.sampleCount, session: RecognitionSession())
      XCTAssertLessThanOrEqual(source.sampleCount - samples.count, VideoAudioStream.tolerance)
    }
  }

  private func logText() throws -> String {
    try String(contentsOf: XCTUnwrap(DiagnosticLog.shared.activeLogURL), encoding: .utf8)
  }

  func testShortEndWithinHalfASecondIsAcceptedWithAWarning() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 3, tones: [440], video: false)
    try VideoFixture.lengthenEdit(by: 13_230, in: url)
    let reader = try AudioFileReader(url: url)
    let samples = try reader.read(0..<reader.sampleCount, session: RecognitionSession())
    let missing = reader.sampleCount - samples.count
    XCTAssertGreaterThan(missing, VideoAudioStream.tolerance)
    XCTAssertLessThanOrEqual(missing, VideoAudioStream.cutOff)
    XCTAssertEqual(hertz(Array(samples[8_000..<24_000])), 440, accuracy: 20)
    XCTAssertTrue(try logText().contains("[file] audio_short_end missing=\(missing)"))
  }

  func testCompletedReadShorterThanHalfASecondIsACutOff() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 3, tones: [440], video: false)
    try VideoFixture.lengthenEdit(by: 30_000, in: url)
    let reader = try AudioFileReader(url: url)
    XCTAssertThrowsError(try reader.read(0..<reader.sampleCount, session: RecognitionSession())) {
      XCTAssertEqual(($0 as? AppFailure)?.key, "audio.could-not-read-the-video")
    }
  }

  func testTrackWithNoPCMAtAllIsAnError() throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 6, tones: [440], fastStart: true)
    try VideoFixture.truncate(url, keeping: 0.2)
    let reader = try AudioFileReader(url: url)
    XCTAssertThrowsError(try reader.sequential().read(8_000, session: RecognitionSession())) {
      XCTAssertEqual(($0 as? AppFailure)?.key, "audio.could-not-read-the-video")
    }
  }

  func testConfirmedProtectionWinsOverALaterLoadingError() async {
    struct Later: Error {}
    do {
      _ = try await MediaAudioFile.selectTrack(
        protected: { true },
        tracks: { () async throws -> [(track: Int, enabled: Bool)] in throw Later() })
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual((error as? AppFailure)?.key, "audio.the-video-is-protected")
    }
  }

  func testAudioFilesAreNotTreatedAsVideo() {
    XCTAssertFalse(MediaAudioFile.isVideo(URL(fileURLWithPath: "/tmp/a.m4a")))
    XCTAssertFalse(MediaAudioFile.isVideo(URL(fileURLWithPath: "/tmp/a.wav")))
    XCTAssertTrue(MediaAudioFile.isVideo(URL(fileURLWithPath: "/tmp/a.MOV")))
  }

  private func runCLI(_ input: URL) async throws -> (Int32, [String: Any]?) {
    let output = temp("json")
    defer { try? FileManager.default.removeItem(at: output) }
    let code = await RecognitionCommandRunner.execute(
      RecognitionOptions(input: input.path, mode: .file, output: output.path))
    let json = (try? Data(contentsOf: output)).flatMap {
      try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
    }
    return (code, json)
  }

  func testCLIRefusesAVideoWithoutSoundWithTheVideoMessage() async throws {
    let url = temp("mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, seconds: 2, tones: [])
    let (code, json) = try await runCLI(url)
    XCTAssertEqual(code, RecognitionExitStatus.processing)
    XCTAssertEqual(
      json?["errors"] as? [String],
      [AppFailure("audio.the-video-has-no-sound").errorDescription ?? ""])
  }

  func testCLITakesAVideoWithSoundThroughTheSameImportPath() async throws {
    let url = temp("mov")
    defer { try? FileManager.default.removeItem(at: url) }
    try VideoFixture.write(url, type: .mov, seconds: 3, tones: [440])
    let (_, json) = try await runCLI(url)
    let input = try XCTUnwrap(json?["input"] as? [String: Any])
    XCTAssertEqual(try XCTUnwrap(input["duration"] as? Double), 3, accuracy: 0.1)
    let videoErrors = ["audio.the-video-has-no-sound", "audio.could-not-read-the-video"].map {
      AppFailure($0).errorDescription ?? ""
    }
    for message in (json?["errors"] as? [String]) ?? [] {
      XCTAssertFalse(videoErrors.contains(message), message)
    }
  }
}
