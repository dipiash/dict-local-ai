import DictApplication
import DictCore
import Synchronization
import XCTest

@testable import DictLocalAI

private final class RecordingPipeline: MeetingRecognizingPipeline, Sendable {
  struct Input: Equatable {
    let decoder: [UInt32]
    let window: AudioWindow
    let offset: Double
    let diarizer: [UInt32]
  }
  private struct State {
    var buffer = MeetingAudioBuffer()
    var inputs: [Input] = []
    var received: [Float] = []
    var random: UInt64
    var failed = false
  }
  private let state: Mutex<State>
  private let drainsWhileAppending: Bool

  init(seed: UInt64, drainsWhileAppending: Bool = true) {
    state = Mutex(State(random: seed))
    self.drainsWhileAppending = drainsWhileAppending
  }

  var inputs: [Input] { state.withLock { $0.inputs } }
  var received: [Float] { state.withLock { $0.received } }
  var failed: Bool { state.withLock { $0.failed } }
  var queued: Int { state.withLock { $0.buffer.count } }

  func append(samples: [Float], at start: Double) -> Bool {
    state.withLock { value in
      value.received += samples
      do { try value.buffer.append(samples, at: start) } catch {
        value.failed = true
        return false
      }
      value.random = value.random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      if drainsWhileAppending, value.random >> 33 & 1 == 0 { Self.drain(&value, final: false) }
      return true
    }
  }

  func finishNow() { state.withLock { Self.drain(&$0, final: true) } }

  func finish(completion: @escaping @MainActor @Sendable (Result<Void, Error>) -> Void) {
    finishNow()
    Task { @MainActor in completion(.success(())) }
  }

  func cancel() {}

  private static func drain(_ value: inout State, final: Bool) {
    while let batch = value.buffer.take(final: final) {
      let local = batch.window.keep.lowerBound - batch.window.read.lowerBound
      let keep = batch.samples[local..<(local + batch.window.keep.count)]
      value.inputs.append(
        Input(
          decoder: batch.samples.map(\.bitPattern), window: batch.window, offset: batch.offset,
          diarizer: keep.map(\.bitPattern)))
    }
  }
}

final class MeetingPathParityTests: IsolatedTestCase {
  private let rate = AudioWindow.sampleRate

  private func noise(_ count: Int, seed: UInt64) -> [Float] {
    var state = seed
    var values = (0..<count).map { _ -> Float in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Float(Int64(bitPattern: state >> 11) % 1_800_000) / 2_000_000
    }
    let special: [Float] = [
      0, 1, -1, 1.5 / 32_768, 2.5 / 32_768, -1.5 / 32_768, -2.5 / 32_768, 0.5 / 32_768,
      -0.5 / 32_768, 1.2, -1.2,
    ]
    for (index, value) in special.enumerated() where index < values.count { values[index] = value }
    return values
  }

  private func folder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private func readBack(_ url: URL) throws -> [Float] {
    let reader = try AudioFileReader(url: url)
    return try reader.read(0..<reader.sampleCount, session: RecognitionSession())
  }

  private func record(
    _ chunks: [(samples: [Float], time: Double)], into pipeline: RecordingPipeline
  ) throws -> URL {
    let directory = folder()
    let audio = try HistoryAudioFile(kind: .meeting, directory: directory)
    let route = MeetingAudioRoute(pipeline: pipeline, audio: audio)
    for chunk in chunks { route.receive(chunk.samples, at: chunk.time) }
    XCTAssertTrue(audio.finalizeSynchronously())
    return directory.appendingPathComponent(audio.name)
  }

  func testPipelineHearsTheRawSignalQuantizedAsTheFileHoldsIt() throws {
    let raw = noise(3 * rate, seed: 1)
    let pipeline = RecordingPipeline(seed: 1)
    let url = try record([(raw, 0)], into: pipeline)
    let stored = try readBack(url)
    XCTAssertEqual(stored.count, raw.count)
    XCTAssertEqual(pipeline.received.map(\.bitPattern), stored.map(\.bitPattern))
    XCTAssertNotEqual(pipeline.received.map(\.bitPattern), raw.map(\.bitPattern))
  }

  private func taps() -> [(samples: [Float], time: Double)] {
    var result: [(samples: [Float], time: Double)] = []
    let signal = noise(40 * rate, seed: 7)
    var position = Int(0.43 * Double(rate))
    var index = 0
    let sizes = [1_024, 441, 4_800, 16_000, 512]
    var jumped = false
    while position < 30 * rate {
      let size = sizes[index % sizes.count]
      index += 1
      var start = position
      if index % 7 == 0 { start -= 90 }
      if index == 11 { start -= 8_000 }
      result.append((Array(signal[start..<(start + size)]), Double(start) / Double(rate)))
      position += size
      if !jumped, position >= 12 * rate {
        position += 3 * rate
        jumped = true
      }
    }
    return result
  }

  @MainActor
  private func replay(_ url: URL, tap: Int, seed: UInt64) async throws -> RecordingPipeline {
    let pipeline = RecordingPipeline(seed: seed)
    let route = MeetingAudioRoute(pipeline: pipeline, audio: nil)
    let random = Mutex(seed)
    let capture = FileReplayCapture(
      url: url, tapSamples: tap,
      pace: {
        let turns = random.withLock { value -> Int in
          value = value &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
          return Int(value >> 33 & 3)
        }
        for _ in 0..<turns { await Task.yield() }
      })
    capture.onSamples = { route.receive($0, at: $1) }
    try await capture.start()
    await capture.waitUntilDelivered()
    await capture.stop()
    pipeline.finishNow()
    return pipeline
  }

  @MainActor
  func testLiveMeetingAndReplayOfItsFileFeedTheSameInput() async throws {
    let live = RecordingPipeline(seed: 3)
    let url = try record(taps(), into: live)
    live.finishNow()
    XCTAssertFalse(live.failed)
    let stored = try readBack(url)
    XCTAssertGreaterThan(stored.count, 20 * rate)
    XCTAssertEqual(live.inputs.first?.window.keep.lowerBound, 0)
    XCTAssertEqual(live.inputs.first?.offset, 0)
    XCTAssertEqual(live.inputs.map(\.window.keep.count).reduce(0, +), stored.count)
    let replayed = try await replay(url, tap: 512, seed: 5)
    XCTAssertEqual(replayed.inputs, live.inputs)
  }

  @MainActor
  func testReplayFeedsTheSameInputAtEveryTapSizeAndPace() async throws {
    let source = PCM16.roundTrip(noise(70 * rate, seed: 3))
    let url = try record([(source, 0)], into: RecordingPipeline(seed: 0))
    let reference = RecordingPipeline(seed: 0)
    _ = reference.append(samples: source, at: 0)
    reference.finishNow()
    XCTAssertGreaterThan(reference.inputs.count, 6)
    for size in [441, 512, 16_000, 960_000] {
      let pipeline = try await replay(url, tap: size, seed: UInt64(size))
      XCTAssertEqual(pipeline.inputs, reference.inputs, "tap size \(size)")
    }
  }

  func testOneWrongStampKeepsLengthAndMarkerPositionsInPipelineAndFile() throws {
    let second = [Float](repeating: 0, count: rate)
    var buffers = (0..<4).map { index -> [Float] in
      var values = second
      values[0] = Float(index + 1) / 8
      return values
    }
    buffers[3][1] = 0.5
    let stamps = [0, 1, 0.5, 3]
    let pipeline = RecordingPipeline(seed: 1, drainsWhileAppending: false)
    let url = try record(Array(zip(buffers, stamps)).map { ($0, $1) }, into: pipeline)
    let stored = try readBack(url)
    XCTAssertEqual(stored.count, 4 * rate)
    XCTAssertEqual(pipeline.received.count, 4 * rate)
    for index in 0..<4 {
      XCTAssertEqual(stored[index * rate], Float(index + 1) / 8, accuracy: 1 / 16_384)
      XCTAssertEqual(pipeline.received[index * rate], stored[index * rate])
    }
  }

  func testLateStartOverTheQueueLimitReachesPipelineAndFile() throws {
    let pipeline = RecordingPipeline(seed: 1, drainsWhileAppending: false)
    let url = try record([(noise(rate, seed: 2), 130)], into: pipeline)
    XCTAssertFalse(pipeline.failed)
    XCTAssertEqual(pipeline.queued, 131 * rate)
    XCTAssertEqual(try readBack(url).count, 131 * rate)
  }

  func testPipelineAndFileStopAtTheSameSampleAndTheReaderOpensTheFile() throws {
    let pipeline = RecordingPipeline(seed: 1, drainsWhileAppending: false)
    let edge = Double(MeetingTimeline.maximumSamples - 4_000) / Double(rate)
    let url = try record([(noise(rate, seed: 2), edge)], into: pipeline)
    XCTAssertEqual(pipeline.queued, MeetingTimeline.maximumSamples)
    let reader = try AudioFileReader(url: url)
    XCTAssertEqual(reader.sampleCount, MeetingTimeline.maximumSamples)
  }
}
