import AVFoundation
import CoreMedia
import CoreVideo

enum VideoFixture {
  struct Failure: Error { let reason: String }

  static func write(
    _ url: URL, type: AVFileType = .mp4, seconds: Double, tones: [Double], video: Bool = true,
    fastStart: Bool = false, audioOffset: Double = 0, switchTo: Double? = nil,
    rate: Double = 44_100
  ) throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: type)
    var audioInputs: [AVAssetWriterInput] = []
    for _ in tones {
      let input = AVAssetWriterInput(
        mediaType: .audio,
        outputSettings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        ])
      writer.add(input)
      audioInputs.append(input)
    }
    var videoInput: AVAssetWriterInput?
    var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    if video {
      let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
          AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ]
      )
      writer.add(input)
      adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
          kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
      videoInput = input
    }
    writer.shouldOptimizeForNetworkUse = fastStart
    guard writer.startWriting() else { throw writer.error ?? Failure(reason: "start") }
    writer.startSession(atSourceTime: .zero)
    var feeds: [(input: AVAssetWriterInput, next: () throws -> Bool)] = []
    if let videoInput, let adaptor {
      var frame = 0
      let frames = Int(seconds * 4)
      feeds.append(
        (
          videoInput,
          {
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixels)
            guard let pixels else { throw Failure(reason: "pixels") }
            guard
              adaptor.append(
                pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 4))
            else { throw writer.error ?? Failure(reason: "append video") }
            frame += 1
            return frame < frames
          }
        ))
    }
    for (input, tone) in zip(audioInputs, tones) {
      var start = 0
      let total = Int(seconds * rate)
      feeds.append(
        (
          input,
          {
            let count = min(4_096, total - start)
            let buffer = try sineBuffer(
              tone: tone, switchTo: switchTo.map { ($0, total / 2) }, rate: rate, first: start,
              count: count, offset: Int(audioOffset * rate))
            guard input.append(buffer) else {
              throw writer.error ?? Failure(reason: "append audio")
            }
            start += count
            return start < total
          }
        ))
    }
    let deadline = Date().addingTimeInterval(20)
    var open = Array(feeds.indices)
    while !open.isEmpty {
      guard Date() < deadline else { throw Failure(reason: "timeout") }
      guard writer.status == .writing else {
        throw writer.error ?? Failure(reason: "writer stopped")
      }
      var progressed = false
      for index in open where feeds[index].input.isReadyForMoreMediaData {
        progressed = true
        if try !feeds[index].next() {
          feeds[index].input.markAsFinished()
          open.removeAll { $0 == index }
        }
      }
      if !progressed { Thread.sleep(forTimeInterval: 0.001) }
    }
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    guard done.wait(timeout: .now() + 20) == .success else {
      throw Failure(reason: "finish timeout")
    }
    guard writer.status == .completed else { throw writer.error ?? Failure(reason: "finish") }
  }

  static func disableTrack(_ index: Int, in url: URL) throws {
    var data = try Data(contentsOf: url)
    let tag = Data("tkhd".utf8)
    var found = 0
    var from = data.startIndex
    while let range = data.range(of: tag, in: from..<data.endIndex) {
      if found == index {
        data[range.upperBound + 3] &= ~1
        try data.write(to: url)
        return
      }
      found += 1
      from = range.upperBound
    }
    throw Failure(reason: "no track header \(index)")
  }

  static func lengthenEdit(by ticks: UInt32, in url: URL) throws {
    var data = try Data(contentsOf: url)
    guard let range = data.range(of: Data("elst".utf8)) else {
      throw Failure(reason: "no edit list")
    }
    let at = range.upperBound + 8
    let old = data[at..<(at + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    let new = old + ticks
    for byte in 0..<4 { data[at + byte] = UInt8((new >> UInt32(24 - 8 * byte)) & 0xFF) }
    try data.write(to: url)
  }

  static func truncate(_ url: URL, keeping fraction: Double) throws {
    let data = try Data(contentsOf: url)
    try data.prefix(Int(Double(data.count) * fraction)).write(to: url)
  }

  private static func sineBuffer(
    tone: Double, switchTo: (tone: Double, from: Int)?, rate: Double, first: Int, count: Int,
    offset: Int
  ) throws
    -> CMSampleBuffer
  {
    var samples = (0..<count).map { index -> Float in
      let at = first + index
      let hertz = switchTo.flatMap { at >= $0.from ? $0.tone : nil } ?? tone
      return Float(sin(Double(at) * 2 * .pi * hertz / rate)) * 0.3
    }
    var description = AudioStreamBasicDescription(
      mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
      mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
      mReserved: 0
    )
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
      allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
      magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    var buffer: CMSampleBuffer?
    let status = CMAudioSampleBufferCreateWithPacketDescriptions(
      allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
      refcon: nil, formatDescription: try unwrap(format), sampleCount: count,
      presentationTimeStamp: CMTime(value: Int64(first + offset), timescale: Int32(rate)),
      packetDescriptions: nil, sampleBufferOut: &buffer)
    guard status == noErr, let buffer else { throw Failure(reason: "sample buffer \(status)") }
    let list = samples.withUnsafeMutableBytes {
      AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
          mNumberChannels: 1, mDataByteSize: UInt32($0.count), mData: $0.baseAddress))
    }
    var copy = list
    let filled = CMSampleBufferSetDataBufferFromAudioBufferList(
      buffer, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
      bufferList: &copy)
    guard filled == noErr else { throw Failure(reason: "fill \(filled)") }
    return buffer
  }

  private static func unwrap<T>(_ value: T?) throws -> T {
    guard let value else { throw Failure(reason: "nil") }
    return value
  }
}
