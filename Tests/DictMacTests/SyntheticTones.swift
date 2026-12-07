import AVFoundation

enum SyntheticTones {
  static let rate = 16_000.0

  static func write(
    _ url: URL, hertz: Double, amplitude: Float, seconds: Double
  ) throws {
    let frames = AVAudioFrameCount(seconds * rate)
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let samples = buffer.floatChannelData![0]
    for index in 0..<Int(frames) {
      samples[index] = amplitude * Float(sin(2 * Double.pi * hertz * Double(index) / rate))
    }
    let file = try AVAudioFile(
      forWriting: url,
      settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
      ])
    try file.write(from: buffer)
  }

  static func samples(of url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(
      pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return Array(
      UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
  }

  static func level(_ samples: [Float], hertz: Double, from: Double, to: Double) -> Double {
    let range = Int(from * rate)..<min(samples.count, Int(to * rate))
    var real = 0.0
    var imaginary = 0.0
    for index in range {
      let angle = 2 * Double.pi * hertz * Double(index) / rate
      real += Double(samples[index]) * cos(angle)
      imaginary += Double(samples[index]) * sin(angle)
    }
    return 2 * (real * real + imaginary * imaginary).squareRoot() / Double(range.count)
  }
}
