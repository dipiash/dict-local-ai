import Foundation

public struct SileroVadState: Equatable, Sendable {
  public static let size = 128
  public static let initial = SileroVadState(
    h: [Float](repeating: 0, count: size), c: [Float](repeating: 0, count: size))
  public var h: [Float]
  public var c: [Float]

  public init(h: [Float], c: [Float]) {
    self.h = h
    self.c = c
  }
}

public enum SileroVadError: Error, Equatable {
  case invalidOutput(frame: Int)
}

public protocol SileroFrameModel {
  func predict(input: [Float], state: SileroVadState) throws -> (
    probability: Float, state: SileroVadState
  )
}

public struct SileroSpeechStream {
  public static let sampleRate = 16_000
  public static let frameSamples = 512
  public static let contextSamples = 64

  private let model: any SileroFrameModel
  private var bufferedSamples: [Float] = []
  private var context = [Float](repeating: 0, count: SileroSpeechStream.contextSamples)
  public private(set) var state = SileroVadState.initial
  public private(set) var frameCount = 0

  public init(model: any SileroFrameModel) {
    self.model = model
  }

  public mutating func append(_ samples: [Float]) throws -> [Float] {
    bufferedSamples.append(contentsOf: samples)
    var offset = 0
    var result: [Float] = []
    defer { bufferedSamples.removeFirst(offset) }
    while bufferedSamples.count - offset >= Self.frameSamples {
      result.append(try inferFrame(Array(bufferedSamples[offset..<offset + Self.frameSamples])))
      offset += Self.frameSamples
    }
    return result
  }

  public mutating func finish() throws -> [Float] {
    guard !bufferedSamples.isEmpty else { return [] }
    let padded =
      bufferedSamples + [Float](repeating: 0, count: Self.frameSamples - bufferedSamples.count)
    let probability = try inferFrame(padded)
    bufferedSamples.removeAll()
    return [probability]
  }

  public mutating func reset() {
    bufferedSamples.removeAll()
    context = [Float](repeating: 0, count: Self.contextSamples)
    state = .initial
    frameCount = 0
  }

  public static func probabilities(for samples: [Float], model: any SileroFrameModel) throws
    -> [Float]
  {
    var stream = SileroSpeechStream(model: model)
    return try stream.append(samples) + stream.finish()
  }

  private mutating func inferFrame(_ frame: [Float]) throws -> Float {
    let input = context + frame
    let output = try model.predict(input: input, state: state)
    guard output.probability.isFinite, (0...1).contains(output.probability) else {
      throw SileroVadError.invalidOutput(frame: frameCount)
    }
    state = output.state
    context = Array(frame.suffix(Self.contextSamples))
    frameCount += 1
    return output.probability
  }
}
