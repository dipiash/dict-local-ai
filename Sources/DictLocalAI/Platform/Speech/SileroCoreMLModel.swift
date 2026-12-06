import CoreML
import DictCore
import Foundation

final class SileroCoreMLModel: SileroFrameModel, @unchecked Sendable {
  static let modelName = "silero_vad_v63.mlmodelc"
  private static let inputLength =
    SileroSpeechStream.contextSamples + SileroSpeechStream.frameSamples
  private let model: MLModel
  private let audio: MLMultiArray
  private let hidden: MLMultiArray
  private let cell: MLMultiArray

  init(modelDirectory: URL, computeUnits: MLComputeUnits) throws {
    let configuration = MLModelConfiguration()
    configuration.computeUnits = computeUnits
    model = try MLModel(
      contentsOf: modelDirectory.appendingPathComponent(Self.modelName),
      configuration: configuration)
    audio = try MLMultiArray(shape: [1, NSNumber(value: Self.inputLength)], dataType: .float32)
    hidden = try MLMultiArray(shape: [1, NSNumber(value: SileroVadState.size)], dataType: .float32)
    cell = try MLMultiArray(shape: [1, NSNumber(value: SileroVadState.size)], dataType: .float32)
  }

  func predict(input: [Float], state: SileroVadState) throws -> (
    probability: Float, state: SileroVadState
  ) {
    guard input.count == Self.inputLength, state.h.count == SileroVadState.size,
      state.c.count == SileroVadState.size
    else { throw SileroCoreMLError.wrongShape }
    Self.copy(input, into: audio)
    Self.copy(state.h, into: hidden)
    Self.copy(state.c, into: cell)
    let features = try MLDictionaryFeatureProvider(dictionary: [
      "audio": MLFeatureValue(multiArray: audio),
      "h": MLFeatureValue(multiArray: hidden),
      "c": MLFeatureValue(multiArray: cell),
    ])
    let output = try model.prediction(from: features)
    guard let probability = output.featureValue(for: "probability")?.multiArrayValue,
      let nextH = output.featureValue(for: "h_out")?.multiArrayValue,
      let nextC = output.featureValue(for: "c_out")?.multiArrayValue,
      probability.count == 1, nextH.count == SileroVadState.size,
      nextC.count == SileroVadState.size
    else { throw SileroCoreMLError.wrongShape }
    return (
      probability[0].floatValue,
      SileroVadState(h: Self.values(of: nextH), c: Self.values(of: nextC))
    )
  }

  private static func copy(_ values: [Float], into array: MLMultiArray) {
    values.withUnsafeBufferPointer { source in
      array.dataPointer.copyMemory(
        from: source.baseAddress!, byteCount: values.count * MemoryLayout<Float>.size)
    }
  }

  private static func values(of array: MLMultiArray) -> [Float] {
    if array.dataType == .float32 {
      return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0) }
    }
    return (0..<array.count).map { array[$0].floatValue }
  }
}

enum SileroCoreMLError: Error {
  case wrongShape
}
