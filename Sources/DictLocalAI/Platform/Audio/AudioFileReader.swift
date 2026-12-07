import AVFoundation
import DictCore

final class AudioFileReader {
  private enum Source {
    case audio(AVAudioFile)
    case video(VideoAudioTrack)
  }
  private let source: Source
  private let url: URL
  let duration: Double
  let sampleCount: Int

  static func inspectDuration(_ url: URL) async throws -> Double {
    try await Task.detached(priority: .userInitiated) {
      try AudioFileReader(url: url).duration
    }.value
  }

  init(url: URL) throws {
    self.url = url
    if MediaAudioFile.isVideo(url) {
      let video = try VideoAudioTrack(url: url, logTracks: true)
      source = .video(video)
      duration = video.duration
    } else {
      let file = try AVAudioFile(forReading: url)
      let rate = file.processingFormat.sampleRate
      guard rate > 0, file.length > 0 else {
        throw AppFailure("audio.the-file-contains-no-audio")
      }
      source = .audio(file)
      duration = Double(file.length) / rate
    }
    guard duration.isFinite, duration <= Double(FileTranscript.maximumSeconds) else {
      throw AppFailure("audio.choose-a-recording-no-longer")
    }
    sampleCount = Int(ceil(duration * Double(AudioWindow.sampleRate)))
  }

  func read(_ range: Range<Int>, session: RecognitionSession) throws -> [Float] {
    switch source {
    case .video(let video): return try video.read(range, session: session)
    case .audio(let file): return try read(range, from: file, session: session)
    }
  }

  private func read(_ range: Range<Int>, from file: AVAudioFile, session: RecognitionSession) throws
    -> [Float]
  {
    let inputFormat = file.processingFormat
    let ratio = inputFormat.sampleRate / Double(AudioWindow.sampleRate)
    let first = AVAudioFramePosition(floor(Double(range.lowerBound) * ratio))
    let last = min(file.length, AVAudioFramePosition(ceil(Double(range.upperBound) * ratio)))
    file.framePosition = first
    guard
      let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
        channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: inputFormat, to: format),
      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 8192)
    else { throw AppFailure("audio.could-not-prepare-the-audio") }
    var samples: [Float] = []
    nonisolated(unsafe) let conversionInput = input
    nonisolated(unsafe) var readError: Error?
    var finished = false
    while !finished {
      if session.cancelled { throw CancellationError() }
      var conversionError: NSError?
      let status = converter.convert(to: output, error: &conversionError) { requested, state in
        if session.cancelled || file.framePosition >= last || readError != nil {
          state.pointee = .endOfStream
          return nil
        }
        do {
          let count = min(
            AVAudioFrameCount(last - file.framePosition),
            min(requested, conversionInput.frameCapacity))
          try file.read(into: conversionInput, frameCount: count)
          state.pointee = conversionInput.frameLength == 0 ? .endOfStream : .haveData
          return conversionInput.frameLength == 0 ? nil : conversionInput
        } catch {
          readError = error
          state.pointee = .endOfStream
          return nil
        }
      }
      if let readError { throw readError }
      if let conversionError { throw conversionError }
      if status == .error { throw AppFailure("audio.could-not-decode-the-audio") }
      if let channel = output.floatChannelData?[0] {
        let count = min(Int(output.frameLength), range.count - samples.count)
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
      }
      finished = status == .endOfStream || samples.count >= range.count
      if output.frameLength == 0 && !finished {
        throw AppFailure("audio.decoding-stopped-before-the-end")
      }
    }
    return samples
  }
}

extension AudioFileReader {
  func sequential() throws -> SequentialAudioReader {
    try SequentialAudioReader(url: url)
  }
}

final class SequentialAudioReader {
  private let nextChunk: () throws -> [Float]?
  private let stop: () -> Void
  private var leftover: [Float] = []
  private var finished = false

  init(url: URL) throws {
    if MediaAudioFile.isVideo(url) {
      let stream = try VideoAudioTrack(url: url).stream()
      nextChunk = { try stream.next() }
      stop = { stream.stop() }
    } else {
      let chunks = try AudioFileChunks(url: url)
      nextChunk = { try chunks.next() }
      stop = {}
    }
  }

  private func checkCancelled(_ session: RecognitionSession) throws {
    guard session.cancelled else { return }
    stop()
    throw CancellationError()
  }

  func read(_ count: Int, session: RecognitionSession) throws -> [Float] {
    try checkCancelled(session)
    while leftover.count < count && !finished {
      try checkCancelled(session)
      if let chunk = try nextChunk() { leftover.append(contentsOf: chunk) } else { finished = true }
    }
    try checkCancelled(session)
    let taken = min(count, leftover.count)
    let result = Array(leftover.prefix(taken))
    leftover.removeFirst(taken)
    return result
  }
}

private final class AudioFileChunks {
  private let file: AVAudioFile
  private let converter: AVAudioConverter
  private let input: AVAudioPCMBuffer
  private let output: AVAudioPCMBuffer
  private var finished = false

  init(url: URL) throws {
    file = try AVAudioFile(forReading: url)
    guard
      let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioWindow.sampleRate),
        channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: file.processingFormat, to: format),
      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
      let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)
    else { throw AppFailure("audio.could-not-prepare-the-audio") }
    self.converter = converter
    self.output = output
    self.input = input
  }

  func next() throws -> [Float]? {
    if finished { return nil }
    let file = self.file
    let input = self.input
    nonisolated(unsafe) var readError: Error?
    var conversionError: NSError?
    let status = converter.convert(to: output, error: &conversionError) { requested, state in
      do {
        let count = min(requested, input.frameCapacity)
        try file.read(into: input, frameCount: count)
      } catch {
        if file.framePosition < file.length { readError = error }
        input.frameLength = 0
      }
      if input.frameLength == 0 {
        state.pointee = .endOfStream
        return nil
      }
      state.pointee = .haveData
      return input
    }
    if let readError { throw readError }
    if let conversionError { throw conversionError }
    if status == .error { throw AppFailure("audio.could-not-decode-the-audio") }
    var samples: [Float] = []
    if let channel = output.floatChannelData?[0] {
      samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
    if status == .endOfStream {
      finished = true
    } else if output.frameLength == 0 {
      throw AppFailure("audio.decoding-stopped-before-the-end")
    }
    return samples
  }
}
