import DictCore
import DictSpeakerEmbedding
import Foundation

struct SpeakerTurnVoice: Sendable {
  let analyzer: VoiceSampleAnalyzer

  func vector(samples: [Float], start: Double, end: Double) throws -> [Float]? {
    let rate = Double(VoiceSampleAudio.sampleRate)
    let first = min(samples.count, max(0, Int((start * rate).rounded())))
    let last = min(samples.count, max(first, Int((end * rate).rounded())))
    guard last > first else { return nil }
    let slice = Array(samples[first..<last])
    let segments = try analyzer.vad(slice).map {
      VoiceEnrollmentGate.SpeechSegment(
        start: Double($0.lowerBound) / rate, end: Double($0.upperBound) / rate)
    }
    guard !segments.isEmpty else { return nil }
    var starts = analyzer.gate.windowStarts(sampleCount: slice.count, segments: segments)
    var length = analyzer.gate.windowSamples
    if starts.isEmpty {
      starts = [0]
      length = min(slice.count, 10 * VoiceSampleAudio.sampleRate)
    }
    let windows = starts.map {
      SpeakerTurnRefiner.Window(
        slot: "reply", start: Double($0) / rate, end: Double($0 + length) / rate)
    }
    let vectors = try analyzer.embedder.embeddings(samples: slice, windows: windows)
    return Self.mean(vectors)
  }

  static func mean(_ vectors: [[Float]]) -> [Float]? {
    guard let size = vectors.first?.count else { return nil }
    var sum = [Double](repeating: 0, count: size)
    for vector in vectors {
      guard vector.count == size, vector.allSatisfy(\.isFinite) else { return nil }
      let norm = vector.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
      guard norm > 1e-6 else { return nil }
      for i in 0..<size { sum[i] += Double(vector[i]) / norm }
    }
    let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
    guard norm > 1e-6 else { return nil }
    return sum.map { Float($0 / norm) }
  }
}
