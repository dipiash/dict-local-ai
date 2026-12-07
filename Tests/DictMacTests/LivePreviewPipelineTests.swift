import DictApplication
import DictCore
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@RecognitionActor
private final class FakeDecoder: SpeechTokenDecoding {
  private(set) var calls = 0
  private let stalledFlag = Mutex(false)
  private var stallNext = false
  nonisolated var stalled: Bool { stalledFlag.withLock { $0 } }
  private let holdFlag = Mutex(false)
  private let heldFlag = Mutex(false)
  private let releasedFlag = Mutex(false)
  nonisolated var held: Bool { heldFlag.withLock { $0 } }
  nonisolated func holdNextCall() { holdFlag.withLock { $0 = true } }
  nonisolated func release() { releasedFlag.withLock { $0 = true } }
  nonisolated let delay = Mutex(0.0)
  nonisolated let ignoresCancel = Mutex(0.0)

  private func takeHold() -> Bool {
    holdFlag.withLock { value in
      defer { value = false }
      return value
    }
  }

  func stallNextCall() { stallNext = true }

  func decodeTokens(
    samples: [Float], window: AudioWindow, cancelled: () -> Bool, includeContext: Bool
  ) throws -> [RecognizedToken] {
    calls += 1
    if takeHold() {
      heldFlag.withLock { $0 = true }
      let limit = ProcessInfo.processInfo.systemUptime + 10
      while !releasedFlag.withLock({ $0 }), ProcessInfo.processInfo.systemUptime < limit {
        Thread.sleep(forTimeInterval: 0.001)
      }
    }
    let blind = ignoresCancel.withLock { value in
      defer { value = 0 }
      return value
    }
    if blind > 0 {
      stalledFlag.withLock { $0 = true }
      Thread.sleep(forTimeInterval: blind)
      if cancelled() { throw CancellationError() }
    }
    let pause = delay.withLock { $0 }
    if pause > 0 { Thread.sleep(forTimeInterval: pause) }
    if stallNext {
      stallNext = false
      stalledFlag.withLock { $0 = true }
      let limit = ProcessInfo.processInfo.systemUptime + 10
      while !cancelled() {
        if ProcessInfo.processInfo.systemUptime > limit { throw AppFailure("test.stall-timeout") }
        Thread.sleep(forTimeInterval: 0.001)
      }
      throw CancellationError()
    }
    var tokens: [RecognizedToken] = []
    let frames = samples.count / AudioWindow.frameSamples
    for frame in stride(from: 0, to: frames, by: 4) {
      let level = Int(abs(samples[frame * AudioWindow.frameSamples]) * 1000)
      tokens.append(
        RecognizedToken(
          time: Double(window.read.lowerBound + frame * AudioWindow.frameSamples) / 16_000,
          piece: " w\(level)"))
    }
    return tokens
  }
}

@MainActor
private final class Results {
  var segments: [TranscriptSegment] = []
  var previews: [String] = []
  var generations: [Int] = []
  var sentSeconds = 0.0
  var lags: [Double] = []
  var text: String { segments.map(\.text).joined(separator: " ") }
}

@MainActor
final class LivePreviewPipelineTests: IsolatedTestCase {
  private let tick = 3_200

  private func audio(seconds: Int) -> [Float] {
    (0..<(seconds * 16_000)).map { index in
      let time = Double(index) / 16_000
      return Float(sin(2 * .pi * 220 * time) * (0.3 + 0.2 * sin(2 * .pi * 0.7 * time)))
    }
  }

  private func makePipeline(_ decoder: FakeDecoder, _ results: Results) async
    -> MeetingRecognitionPipeline
  {
    await MeetingRecognitionPipeline(
      model: decoder, speakerModels: nil, singleSpeaker: true,
      onUpdate: { segments, end in
        results.segments.append(contentsOf: segments)
        results.lags.append(results.sentSeconds - (end + 3.04))
      },
      onFailure: { _ in }, onFinalize: { _, _ in })
  }

  private func finish(_ pipeline: MeetingRecognitionPipeline) async -> Result<Void, Error> {
    await withCheckedContinuation { continuation in
      pipeline.finish { continuation.resume(returning: $0) }
    }
  }

  private func feed(
    _ samples: [Float], to pipeline: MeetingRecognitionPipeline, results: Results,
    preview: Bool, until limit: Int? = nil
  ) async {
    var sent = 0
    let end = limit ?? samples.count
    while sent < end {
      let next = min(sent + tick, end)
      pipeline.append(samples: Array(samples[sent..<next]), at: Double(sent) / 16_000)
      sent = next
      results.sentSeconds = Double(sent) / 16_000
      await pipeline.waitForDrain()
      if preview {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          let started = pipeline.requestPreview { text, _ in
            results.previews.append(text)
            continuation.resume()
          }
          if !started { continuation.resume() }
        }
      }
    }
  }

  func testFinalTextIsTheSameWithAndWithoutPreview() async throws {
    let samples = audio(seconds: 40)
    let plain = Results()
    let plainPipeline = await makePipeline(FakeDecoder(), plain)
    await feed(samples, to: plainPipeline, results: plain, preview: false)
    guard case .success = await finish(plainPipeline) else { return XCTFail("plain run failed") }

    let previewed = Results()
    let previewedPipeline = await makePipeline(FakeDecoder(), previewed)
    await feed(samples, to: previewedPipeline, results: previewed, preview: true)
    guard case .success = await finish(previewedPipeline) else {
      return XCTFail("preview run failed")
    }

    XCTAssertFalse(plain.text.isEmpty)
    XCTAssertEqual(Array(plain.text.utf8), Array(previewed.text.utf8))
    XCTAssertEqual(plain.segments, previewed.segments)
    XCTAssertGreaterThan(previewed.previews.count, 100)
    XCTAssertTrue(previewed.previews.contains { !$0.isEmpty })
    XCTAssertTrue(plain.previews.isEmpty)
  }

  func testPreviewTextIsTheNewestAudioAndNotTextThatIsAlreadyFinal() async throws {
    let samples = audio(seconds: 30)
    let results = Results()
    let pipeline = await makePipeline(FakeDecoder(), results)
    await feed(samples, to: pipeline, results: results, preview: false, until: 5 * 16_000)
    let text = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
      let started = pipeline.requestPreview { text, _ in continuation.resume(returning: text) }
      if !started { continuation.resume(returning: "") }
    }
    XCTAssertTrue(results.segments.isEmpty)
    let words = 5 * 16_000 / (4 * AudioWindow.frameSamples) + 1
    XCTAssertEqual(text.split(separator: " ").count, words)
    pipeline.cancel()
  }

  func testNoNewPassStartsWhileOneIsRunningAndStopEndsItWithTheSameFinalText() async throws {
    let samples = audio(seconds: 20)
    let plain = Results()
    let plainPipeline = await makePipeline(FakeDecoder(), plain)
    await feed(samples, to: plainPipeline, results: plain, preview: false)
    guard case .success = await finish(plainPipeline) else { return XCTFail("plain run failed") }

    let decoder = FakeDecoder()
    let results = Results()
    let pipeline = await makePipeline(decoder, results)
    await feed(samples, to: pipeline, results: results, preview: false)
    await decoder.stallNextCall()
    XCTAssertTrue(pipeline.requestPreview { text, _ in results.previews.append(text) })
    while !decoder.stalled { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertFalse(pipeline.requestPreview { text, _ in results.previews.append(text) })

    let began = ProcessInfo.processInfo.systemUptime
    guard case .success = await finish(pipeline) else { return XCTFail("final pass failed") }
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 5)
    XCTAssertEqual(Array(plain.text.utf8), Array(results.text.utf8))
    XCTAssertTrue(results.previews.isEmpty)
    XCTAssertFalse(pipeline.requestPreview { text, _ in results.previews.append(text) })
  }

  func testWindowThatBecomesReadyCancelsTheRunningPassAndIsDecoded() async throws {
    let decoder = FakeDecoder()
    let results = Results()
    let pipeline = await makePipeline(decoder, results)
    let samples = audio(seconds: 20)
    await feed(samples, to: pipeline, results: results, preview: false, until: 5 * 16_000)
    await decoder.stallNextCall()
    XCTAssertTrue(pipeline.requestPreview { text, _ in results.previews.append(text) })
    while !decoder.stalled { try await Task.sleep(for: .milliseconds(5)) }

    let began = ProcessInfo.processInfo.systemUptime
    pipeline.append(samples: Array(samples[(5 * 16_000)..<(12 * 16_000)]), at: 5)
    await pipeline.waitForDrain()
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 5)
    XCTAssertEqual(results.segments.count, 1)
    XCTAssertEqual(results.segments.first?.start, 0)
    XCTAssertTrue(results.previews.isEmpty)
    pipeline.cancel()
  }

  func testNoPassStartsWhileAWindowIsReadyAndWindowsKeepTheirOrder() async throws {
    let samples = audio(seconds: 30)
    let plain = Results()
    let plainPipeline = await makePipeline(FakeDecoder(), plain)
    await feed(samples, to: plainPipeline, results: plain, preview: false)
    guard case .success = await finish(plainPipeline) else { return XCTFail("plain run failed") }

    let decoder = FakeDecoder()
    let results = Results()
    let pipeline = await makePipeline(decoder, results)
    decoder.holdNextCall()
    pipeline.append(samples: Array(samples[0..<(20 * 16_000)]), at: 0)
    while !decoder.held { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertFalse(pipeline.requestPreview { text, _ in results.previews.append(text) })
    decoder.release()
    await pipeline.waitForDrain()
    await feed(
      Array(samples[(20 * 16_000)...]), to: pipeline, results: results, preview: false)
    guard case .success = await finish(pipeline) else { return XCTFail("run failed") }

    XCTAssertEqual(results.segments.map(\.start), results.segments.map(\.start).sorted())
    XCTAssertEqual(Array(results.text.utf8), Array(plain.text.utf8))
    XCTAssertTrue(results.previews.isEmpty)
  }

  func testSlowDecoderWithPreviewDoesNotMakeWindowsFallBehindDuringRecording() async throws {
    let samples = audio(seconds: 60)
    func run(preview: Bool) async -> (Results, Bool) {
      let decoder = FakeDecoder()
      decoder.delay.withLock { $0 = 0.02 }
      let results = Results()
      let pipeline = await makePipeline(decoder, results)
      var sent = 0
      while sent < samples.count {
        let next = min(sent + tick, samples.count)
        results.sentSeconds = Double(next) / 16_000
        pipeline.append(samples: Array(samples[sent..<next]), at: Double(sent) / 16_000)
        sent = next
        if preview { pipeline.requestPreview { text, _ in results.previews.append(text) } }
        try? await Task.sleep(for: .milliseconds(10))
      }
      let during = results.lags.count
      guard case .success = await finish(pipeline) else { return (results, false) }
      XCTAssertGreaterThanOrEqual(during, 4)
      return (results, true)
    }
    let plain = await run(preview: false)
    let previewed = await run(preview: true)
    XCTAssertTrue(plain.1)
    XCTAssertTrue(previewed.1)
    XCTAssertGreaterThan(previewed.0.previews.count, 10)
    XCTAssertEqual(
      previewed.0.segments.map(\.start), previewed.0.segments.map(\.start).sorted())
    XCTAssertEqual(Array(plain.0.text.utf8), Array(previewed.0.text.utf8))
    let worstPlain = plain.0.lags.prefix(6).max() ?? 0
    let worstPreviewed = previewed.0.lags.prefix(6).max() ?? 0
    XCTAssertLessThanOrEqual(worstPreviewed, worstPlain + 1.5)
    XCTAssertLessThanOrEqual(
      LagTrend.growth(of: previewed.0.lags) ?? 0, (LagTrend.growth(of: plain.0.lags) ?? 0) + 1.5)
  }

  func testStopInsideAStageThatIgnoresCancelWaitsOnlyForThatStage() async throws {
    let samples = audio(seconds: 20)
    let plain = Results()
    let plainPipeline = await makePipeline(FakeDecoder(), plain)
    await feed(samples, to: plainPipeline, results: plain, preview: false)
    guard case .success = await finish(plainPipeline) else { return XCTFail("plain run failed") }

    let decoder = FakeDecoder()
    let results = Results()
    let pipeline = await makePipeline(decoder, results)
    await feed(samples, to: pipeline, results: results, preview: false)
    decoder.ignoresCancel.withLock { $0 = 0.4 }
    XCTAssertTrue(pipeline.requestPreview { text, _ in results.previews.append(text) })
    while !decoder.stalled { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(pipeline.cancelPreview(), .decoding)

    let began = ProcessInfo.processInfo.systemUptime
    guard case .success = await finish(pipeline) else { return XCTFail("final pass failed") }
    let waited = ProcessInfo.processInfo.systemUptime - began
    XCTAssertLessThan(waited, 0.4 + 1.0)
    XCTAssertEqual(Array(plain.text.utf8), Array(results.text.utf8))
    XCTAssertTrue(results.previews.isEmpty)
  }

  func testCancelPreviewReportsWhatThePassWasDoing() async throws {
    let decoder = FakeDecoder()
    let results = Results()
    let pipeline = await makePipeline(decoder, results)
    XCTAssertEqual(pipeline.cancelPreview(), .idle)
    await feed(audio(seconds: 5), to: pipeline, results: results, preview: false)
    await decoder.stallNextCall()
    XCTAssertTrue(pipeline.requestPreview { _, _ in })
    while !decoder.stalled { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(pipeline.cancelPreview(), .decoding)
    pipeline.cancel()
  }

  func testPreviewRequestedAfterAWindowWasTakenIsStillDeliveredWithItsGeneration() async throws {
    let samples = audio(seconds: 20)
    let decoder = FakeDecoder()
    let results = Results()
    let pipeline = await makePipeline(decoder, results)
    decoder.holdNextCall()
    pipeline.append(samples: Array(samples[0..<(12 * 16_000)]), at: 0)
    while !decoder.held { try await Task.sleep(for: .milliseconds(5)) }
    let generation = await withCheckedContinuation {
      (continuation: CheckedContinuation<Int, Never>) in
      let started = pipeline.requestPreview { _, generation in
        continuation.resume(returning: generation)
      }
      XCTAssertTrue(started)
      decoder.release()
    }
    XCTAssertEqual(generation, 1)
    pipeline.cancel()
  }
}
