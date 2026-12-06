import AVFoundation
import Foundation

enum HistoryAudioFinish {
  case completed
  case timedOut(untilDone: @Sendable () -> Void)
  case failed(Error)
}

protocol HistoryAudioOutput: AnyObject {
  func append(_ samples: ArraySlice<Float>, atFrame frame: Int64) throws
  func finish() -> HistoryAudioFinish
  func cancel()
}

final class AssetWriterAudioOutput: HistoryAudioOutput {
  static let fragmentSeconds = 5.0
  static let dictationFragmentSeconds = 1.0
  private static let rate = 16_000.0
  private static let appendTimeout: TimeInterval = 10
  private static let finishTimeout: TimeInterval = 10

  struct Failure: Error { let detail: String }

  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let format: CMAudioFormatDescription

  init(url: URL, realTime: Bool, fragmentSeconds: Double = AssetWriterAudioOutput.fragmentSeconds)
    throws
  {
    writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
    writer.movieFragmentInterval = CMTime(seconds: fragmentSeconds, preferredTimescale: 600)
    input = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatAppleLossless,
        AVSampleRateKey: Self.rate,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitDepthHintKey: 16,
      ])
    input.expectsMediaDataInRealTime = realTime
    guard writer.canAdd(input) else { throw Failure(detail: "cannot_add_input") }
    writer.add(input)
    var description = AudioStreamBasicDescription(
      mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
      mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
      mReserved: 0)
    var created: CMAudioFormatDescription?
    let status = CMAudioFormatDescriptionCreate(
      allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
      magicCookie: nil, extensions: nil, formatDescriptionOut: &created)
    guard status == noErr, let created else { throw Failure(detail: "format_\(status)") }
    format = created
    guard writer.startWriting() else {
      throw writer.error ?? Failure(detail: "start_writing")
    }
    writer.startSession(atSourceTime: .zero)
  }

  func append(_ samples: ArraySlice<Float>, atFrame frame: Int64) throws {
    let bytes = samples.count * MemoryLayout<Float>.size
    var block: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
      allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
      customBlockSource: nil, offsetToData: 0, dataLength: bytes,
      flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard status == noErr, let block else { throw Failure(detail: "block_\(status)") }
    status = samples.withUnsafeBytes {
      CMBlockBufferReplaceDataBytes(
        with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
    }
    guard status == noErr else { throw Failure(detail: "copy_\(status)") }
    var buffer: CMSampleBuffer?
    status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
      allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count,
      presentationTimeStamp: CMTime(value: frame, timescale: Int32(Self.rate)),
      packetDescriptions: nil, sampleBufferOut: &buffer)
    guard status == noErr, let buffer else { throw Failure(detail: "sample_\(status)") }
    let deadline = Date().addingTimeInterval(Self.appendTimeout)
    while !input.isReadyForMoreMediaData {
      guard writer.status == .writing, Date() < deadline else {
        throw writer.error ?? Failure(detail: "not_ready")
      }
      Thread.sleep(forTimeInterval: 0.001)
    }
    guard input.append(buffer) else { throw writer.error ?? Failure(detail: "append") }
  }

  func finish() -> HistoryAudioFinish {
    guard writer.status == .writing else {
      return .failed(writer.error ?? Failure(detail: "not_writing"))
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    guard done.wait(timeout: .now() + Self.finishTimeout) == .success else {
      return .timedOut(untilDone: { done.wait() })
    }
    guard writer.status == .completed else {
      return .failed(writer.error ?? Failure(detail: "not_completed"))
    }
    return .completed
  }

  func cancel() { writer.cancelWriting() }
}
