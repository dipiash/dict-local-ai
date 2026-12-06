import XCTest

@testable import DictCore

private final class RecordingModel: SileroFrameModel, @unchecked Sendable {
  var inputs: [[Float]] = []
  var states: [SileroVadState] = []
  var failAtCall: Int?
  var output: Float?

  func predict(input: [Float], state: SileroVadState) throws -> (
    probability: Float, state: SileroVadState
  ) {
    if failAtCall == inputs.count + 1 {
      failAtCall = nil
      throw NSError(domain: "test", code: 1)
    }
    inputs.append(input)
    states.append(state)
    var next = state
    next.h[0] = state.h[0] + 1
    next.c[0] = input.suffix(512).reduce(0, +)
    return (output ?? input[64], next)
  }
}

final class SileroSpeechStreamTests: XCTestCase {
  private func ramp(_ count: Int) -> [Float] {
    (0..<count).map { Float($0 % 1000) / 2000 }
  }

  func testWholeFramesGiveOneProbabilityEach() throws {
    let model = RecordingModel()
    var stream = SileroSpeechStream(model: model)
    XCTAssertEqual(try stream.append(ramp(1024)).count, 2)
    XCTAssertEqual(try stream.finish(), [])
    XCTAssertEqual(stream.frameCount, 2)
    XCTAssertTrue(model.inputs.allSatisfy { $0.count == 576 })
  }

  func testFirstFrameHasZeroContextAndNextFrameGetsTheLast64Samples() throws {
    let model = RecordingModel()
    let samples = ramp(1024)
    _ = try SileroSpeechStream.probabilities(for: samples, model: model)
    XCTAssertEqual(Array(model.inputs[0][0..<64]), [Float](repeating: 0, count: 64))
    XCTAssertEqual(Array(model.inputs[0][64...]), Array(samples[0..<512]))
    XCTAssertEqual(Array(model.inputs[1][0..<64]), Array(samples[448..<512]))
    XCTAssertEqual(Array(model.inputs[1][64...]), Array(samples[512..<1024]))
  }

  func testStateCarriesFromFrameToFrame() throws {
    let model = RecordingModel()
    var stream = SileroSpeechStream(model: model)
    _ = try stream.append(ramp(512 * 3))
    XCTAssertEqual(model.states[0], .initial)
    XCTAssertEqual(model.states.map { $0.h[0] }, [0, 1, 2])
    XCTAssertEqual(stream.state.h[0], 3)
    XCTAssertEqual(model.states[2].c[0], model.inputs[1].suffix(512).reduce(0, +))
  }

  func testPartialFrameWaitsAndFinishPadsWithZeros() throws {
    let model = RecordingModel()
    var stream = SileroSpeechStream(model: model)
    XCTAssertEqual(try stream.append(ramp(700)).count, 1)
    let tail = try stream.finish()
    XCTAssertEqual(tail.count, 1)
    XCTAssertEqual(Array(model.inputs[1][64..<64 + 188]), Array(ramp(700)[512...]))
    XCTAssertEqual(Array(model.inputs[1][(64 + 188)...]), [Float](repeating: 0, count: 324))
    XCTAssertEqual(try stream.finish(), [])
  }

  func testContextAfterPaddedFrameComesFromThePaddedFrame() throws {
    let model = RecordingModel()
    var stream = SileroSpeechStream(model: model)
    _ = try stream.append(ramp(100))
    _ = try stream.finish()
    XCTAssertEqual(Array(stream.state.h.prefix(1)), [1])
    XCTAssertEqual(model.inputs.count, 1)
    XCTAssertEqual(Array(model.inputs[0][(64 + 100)...]), [Float](repeating: 0, count: 412))
  }

  func testFeedingInOddChunksGivesTheSameInputsAsOneShot() throws {
    let samples = ramp(512 * 9 + 123)
    let whole = RecordingModel()
    let expected = try SileroSpeechStream.probabilities(for: samples, model: whole)
    for size in [1, 100, 511, 513, 1000, 4096] {
      let chunked = RecordingModel()
      var stream = SileroSpeechStream(model: chunked)
      var got: [Float] = []
      var start = 0
      while start < samples.count {
        let end = min(start + size, samples.count)
        got += try stream.append(Array(samples[start..<end]))
        start = end
      }
      got += try stream.finish()
      XCTAssertEqual(got, expected, "chunk \(size)")
      XCTAssertEqual(chunked.inputs, whole.inputs, "chunk \(size)")
      XCTAssertEqual(chunked.states, whole.states, "chunk \(size)")
    }
  }

  func testResetStartsFromZeroStateAndContext() throws {
    let model = RecordingModel()
    var stream = SileroSpeechStream(model: model)
    _ = try stream.append(ramp(512 * 2 + 5))
    stream.reset()
    XCTAssertEqual(stream.state, .initial)
    XCTAssertEqual(stream.frameCount, 0)
    _ = try stream.append(ramp(512))
    XCTAssertEqual(model.states.last, .initial)
    XCTAssertEqual(Array(model.inputs.last![0..<64]), [Float](repeating: 0, count: 64))
  }

  func testFailedStepKeepsStateAndSamplesForARetry() throws {
    let model = RecordingModel()
    model.failAtCall = 2
    var stream = SileroSpeechStream(model: model)
    XCTAssertThrowsError(try stream.append(ramp(1024)))
    XCTAssertEqual(stream.frameCount, 1)
    XCTAssertEqual(stream.state.h[0], 1)
    XCTAssertEqual(try stream.append([]).count, 1)
    XCTAssertEqual(stream.frameCount, 2)
    XCTAssertEqual(model.inputs[1], Array(model.inputs[1][0..<64]) + Array(ramp(1024)[512...]))
  }

  func testNonFiniteOrOutOfRangeProbabilityIsRejected() {
    for bad in [Float.nan, .infinity, -0.1, 1.5] {
      let model = RecordingModel()
      model.output = bad
      var stream = SileroSpeechStream(model: model)
      XCTAssertThrowsError(try stream.append(ramp(512))) {
        XCTAssertEqual($0 as? SileroVadError, .invalidOutput(frame: 0))
      }
      XCTAssertEqual(stream.state, .initial)
    }
  }

  func testEmptyInputGivesNoFrames() throws {
    var stream = SileroSpeechStream(model: RecordingModel())
    XCTAssertEqual(try stream.append([]), [])
    XCTAssertEqual(try stream.finish(), [])
  }
}
