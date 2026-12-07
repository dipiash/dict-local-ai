import AVFoundation
import DictCore
import XCTest

@testable import DictLocalAI

final class MeetingAudioMixTests: IsolatedTestCase {
  private static let rate = 16_000.0
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: folder)
  }

  private func tone(_ name: String, hertz: Double, amplitude: Float, seconds: Double) throws -> URL
  {
    let url = folder.appendingPathComponent(name)
    let frames = AVAudioFrameCount(seconds * Self.rate)
    let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let samples = buffer.floatChannelData![0]
    for index in 0..<Int(frames) {
      samples[index] = amplitude * Float(sin(2 * Double.pi * hertz * Double(index) / Self.rate))
    }
    let file = try AVAudioFile(
      forWriting: url,
      settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
      ])
    try file.write(from: buffer)
    return url
  }

  private func level(_ samples: [Float], hertz: Double, from: Double, to: Double) -> Double {
    let range = Int(from * Self.rate)..<min(samples.count, Int(to * Self.rate))
    var real = 0.0
    var imaginary = 0.0
    for index in range {
      let angle = 2 * Double.pi * hertz * Double(index) / Self.rate
      real += Double(samples[index]) * cos(angle)
      imaginary += Double(samples[index]) * sin(angle)
    }
    return 2 * (real * real + imaginary * imaginary).squareRoot() / Double(range.count)
  }

  private func render(
    system: URL, microphone: URL, intervals: [ClosedRange<Double>]
  ) async throws -> (samples: [Float], duration: Double) {
    let mix = try await MeetingAudioMix.make(
      system: system, microphone: microphone, intervals: intervals)
    let output = folder.appendingPathComponent(UUID().uuidString + ".m4a")
    try await mix.export(to: output)
    let file = try AVAudioFile(forReading: output)
    let buffer = AVAudioPCMBuffer(
      pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    XCTAssertEqual(file.processingFormat.sampleRate, Self.rate)
    let samples = Array(
      UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    return (samples, mix.duration)
  }

  func testMicrophoneIsHeardOnlyInsideTheIntervalsAndTheSystemTrackPlaysWhole() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 8)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 8)
    let result = try await render(
      system: system, microphone: microphone, intervals: [2...3, 5...6])
    for (from, to) in [(0.2, 1.8), (3.2, 4.8), (6.2, 7.8)] {
      XCTAssertLessThan(level(result.samples, hertz: 1_000, from: from, to: to), 0.01)
    }
    for (from, to) in [(2.2, 2.8), (5.2, 5.8)] {
      XCTAssertEqual(level(result.samples, hertz: 1_000, from: from, to: to), 0.5, accuracy: 0.08)
    }
    for (from, to) in [(0.2, 1.8), (2.2, 2.8), (3.2, 4.8), (6.2, 7.8)] {
      XCTAssertEqual(level(result.samples, hertz: 440, from: from, to: to), 0.2, accuracy: 0.04)
    }
    XCTAssertEqual(result.duration, 8, accuracy: 0.01)
    XCTAssertEqual(Double(result.samples.count) / Self.rate, 8, accuracy: 0.01)
  }

  func testMicrophoneRisesAndFallsOverTheFadeNotInOneSample() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 4)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 4)
    let result = try await render(system: system, microphone: microphone, intervals: [1...3])
    func window(_ from: Double) -> Double {
      level(result.samples, hertz: 1_000, from: from, to: from + 0.005)
    }
    XCTAssertLessThan(window(0.985), 0.03)
    XCTAssertEqual(window(1.005), 0.5 * 0.25, accuracy: 0.05)
    XCTAssertEqual(window(1.040), 0.5, accuracy: 0.05)
    XCTAssertEqual(window(2.900), 0.5, accuracy: 0.05)
    XCTAssertEqual(window(2.990), 0.5 * 0.25, accuracy: 0.05)
    XCTAssertLessThan(window(3.010), 0.03)
  }

  func testShorterMicrophoneFileKeepsTheSystemDuration() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 6)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 3)
    let result = try await render(system: system, microphone: microphone, intervals: [1...5])
    XCTAssertEqual(result.duration, 6, accuracy: 0.01)
    XCTAssertEqual(level(result.samples, hertz: 1_000, from: 1.2, to: 2.8), 0.5, accuracy: 0.08)
    XCTAssertLessThan(level(result.samples, hertz: 1_000, from: 3.3, to: 4.8), 0.01)
  }

  func testNoIntervalsKeepsTheMicrophoneSilent() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 3)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 3)
    let result = try await render(system: system, microphone: microphone, intervals: [])
    XCTAssertLessThan(level(result.samples, hertz: 1_000, from: 0.2, to: 2.8), 0.01)
    XCTAssertEqual(level(result.samples, hertz: 440, from: 0.2, to: 2.8), 0.2, accuracy: 0.04)
  }

  func testNotAudioFileFailsInsteadOfPlayingSilence() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 2)
    let broken = folder.appendingPathComponent("mic.m4a")
    try Data([1, 2, 3]).write(to: broken)
    do {
      _ = try await MeetingAudioMix.make(system: system, microphone: broken, intervals: [0...1])
      XCTFail("Expected a failure")
    } catch {}
  }

  func testExportedFileIsReadableByTheOwnerOnly() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 2)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 2)
    let mix = try await MeetingAudioMix.make(
      system: system, microphone: microphone, intervals: [0.5...1])
    let output = folder.appendingPathComponent("out.m4a")
    try await mix.export(to: output)
    let mode = try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions]
    XCTAssertEqual(mode as? Int, 0o600)
  }

  @MainActor
  func testPlayerRefusesAnUnreadableMicrophoneFile() throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 2)
    let broken = folder.appendingPathComponent("mic.m4a")
    try Data([1, 2, 3]).write(to: broken)
    XCTAssertThrowsError(
      try MixedArchivedAudioPlayback(system: system, microphone: broken, intervals: [0...1]))
  }

  func testShortMicrophoneFadesOutBeforeItsEndInsteadOfBeingCut() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 6)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 3)
    let mix = try await MeetingAudioMix.make(
      system: system, microphone: microphone, intervals: [1...5])
    XCTAssertEqual(mix.intervals, [1...3])
    let result = try await render(system: system, microphone: microphone, intervals: [1...5])
    func window(_ from: Double) -> Double {
      level(result.samples, hertz: 1_000, from: from, to: from + 0.005)
    }
    XCTAssertEqual(window(2.900), 0.5, accuracy: 0.05)
    XCTAssertEqual(window(2.990), 0.5 * 0.25, accuracy: 0.05)
  }

  private func fileCount(in folder: URL) throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).count
  }

  private func makeMix(seconds: Double = 2) async throws -> (
    mix: MeetingAudioMix, system: URL, mic: URL
  ) {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: seconds)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: seconds)
    let mix = try await MeetingAudioMix.make(
      system: system, microphone: microphone, intervals: [0.5...1])
    return (mix, system, microphone)
  }

  func testExportRefusesAnInputFileAndKeepsIt() async throws {
    let (mix, system, microphone) = try await makeMix()
    let systemBytes = try Data(contentsOf: system)
    let microphoneBytes = try Data(contentsOf: microphone)
    for target in [system, microphone] {
      do {
        try await mix.export(to: target)
        XCTFail("Expected the output to be refused")
      } catch is MeetingAudioMix.Rejected {}
    }
    XCTAssertEqual(try Data(contentsOf: system), systemBytes)
    XCTAssertEqual(try Data(contentsOf: microphone), microphoneBytes)
  }

  func testExportRefusesASymlinkAndAHardLinkOfAnInput() async throws {
    let (mix, system, _) = try await makeMix()
    let bytes = try Data(contentsOf: system)
    let symlink = folder.appendingPathComponent("link.m4a")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: system)
    let hardLink = folder.appendingPathComponent("hard.m4a")
    try FileManager.default.linkItem(at: system, to: hardLink)
    for target in [symlink, hardLink] {
      do {
        try await mix.export(to: target)
        XCTFail("Expected the output to be refused")
      } catch is MeetingAudioMix.Rejected {}
    }
    XCTAssertEqual(try Data(contentsOf: system), bytes)
  }

  func testExportRefusesAFolderAndKeepsItsContent() async throws {
    let (mix, _, _) = try await makeMix()
    let target = folder.appendingPathComponent("target")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let inside = target.appendingPathComponent("keep.txt")
    try Data("keep".utf8).write(to: inside)
    do {
      try await mix.export(to: target)
      XCTFail("Expected the folder to be refused")
    } catch is MeetingAudioMix.Rejected {}
    XCTAssertEqual(try Data(contentsOf: inside), Data("keep".utf8))
  }

  func testExportReplacesAnOldOutputAndLeavesNoTemporaryFile() async throws {
    let (mix, _, _) = try await makeMix()
    let target = folder.appendingPathComponent("out.m4a")
    try Data("old".utf8).write(to: target)
    let before = try fileCount(in: folder)
    try await mix.export(to: target)
    XCTAssertNotEqual(try Data(contentsOf: target), Data("old".utf8))
    XCTAssertNoThrow(try AVAudioFile(forReading: target))
    XCTAssertEqual(try fileCount(in: folder), before, "no .mix-* leftovers")
    let mode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions]
    XCTAssertEqual(mode as? Int, 0o600)
  }

  func testFailedWriteKeepsTheOldOutputAndLeavesNothingBehind() async throws {
    let (mix, _, _) = try await makeMix()
    let target = folder.appendingPathComponent("out.m4a")
    try Data("old".utf8).write(to: target)
    let before = try fileCount(in: folder)
    struct Interrupted: Error {}
    XCTAssertThrowsError(
      try mix.publish(
        to: target,
        write: {
          try Data("partial".utf8).write(to: $0)
          throw Interrupted()
        })
    ) { XCTAssertTrue($0 is Interrupted) }
    XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
    XCTAssertEqual(try fileCount(in: folder), before)
  }

  @MainActor
  func testMixOpenedAndDroppedLeavesNoObserversAndObservingRegistersThem() throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 3)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 3)
    let playback = try MixedArchivedAudioPlayback(
      system: system, microphone: microphone, intervals: [1...2])
    XCTAssertEqual(playback.observerCount, 0)
    playback.observeEnd()
    XCTAssertEqual(playback.observerCount, 2)
    playback.stop()
    XCTAssertEqual(playback.observerCount, 0)
  }

  @MainActor
  func testClicksBeyondTheEndDoNotLeaveObserversOfTheOpenedMixes() throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 3)
    _ = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 3)
    var opened: [MixedArchivedAudioPlayback] = []
    let controller = HistoryPlaybackController(
      directory: folder,
      open: {
        let playback = try MixedArchivedAudioPlayback(
          system: $0.system, microphone: $0.microphone!.url, intervals: $0.microphone!.intervals)
        opened.append(playback)
        return playback
      })
    let track = HistoryMicrophoneTrack(
      document: {
        var document = FileTranscript(source: "meeting", duration: 3)
        document.ownVoiceAudioFile = "mic.wav"
        document.segments = [
          TranscriptSegment(start: 1, end: 2, text: "x", channel: OwnVoice.channel)
        ]
        return document
      }())
    for _ in 0..<4 {
      try controller.play(
        id: UUID(), audioFile: system.lastPathComponent, microphone: track, from: 100)
    }
    XCTAssertEqual(opened.count, 4)
    XCTAssertEqual(opened.map(\.observerCount), [0, 0, 0, 0])
    XCTAssertFalse(controller.isTracking)
  }

  @MainActor
  func testSeekReachesTheTargetAfterItCompletesAndStaysThere() async throws {
    let system = try tone("system.wav", hertz: 440, amplitude: 0.2, seconds: 6)
    let microphone = try tone("mic.wav", hertz: 1_000, amplitude: 0.5, seconds: 5)
    let playback = try MixedArchivedAudioPlayback(
      system: system, microphone: microphone, intervals: [1...2])
    XCTAssertEqual(playback.duration, 6, accuracy: 0.01)
    playback.currentTime = 3.5
    let deadline = Date().addingTimeInterval(10)
    while abs(playback.currentTime - 3.5) > 0.05, Date() < deadline {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    XCTAssertEqual(playback.currentTime, 3.5, accuracy: 0.05)
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(playback.currentTime, 3.5, accuracy: 0.05, "paused, so the target holds")
    playback.stop()
  }
}
