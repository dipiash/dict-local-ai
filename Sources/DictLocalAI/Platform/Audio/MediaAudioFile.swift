import AVFoundation
import DictCore
import UniformTypeIdentifiers

enum MediaAudioFile {
  static func isVideo(_ url: URL) -> Bool {
    UTType(filenameExtension: url.pathExtension.lowercased())?.conforms(to: .movie) ?? false
  }

  static var chooserTypes: [UTType] {
    [.audio, .mpeg4Movie, .quickTimeMovie] + [UTType(filenameExtension: "m4v")].compactMap { $0 }
  }

  static func selectTrack<Track>(
    protected: () async throws -> Bool,
    tracks: () async throws -> [(track: Track, enabled: Bool)]
  ) async throws -> (track: Track, count: Int, enabled: Int) {
    if try await protected() { throw AppFailure("audio.the-video-is-protected") }
    let all = try await tracks()
    guard let first = all.first(where: { $0.enabled }) else {
      throw AppFailure("audio.the-video-has-no-sound")
    }
    return (first.track, all.count, all.filter { $0.enabled }.count)
  }
}

private struct TrackBox: @unchecked Sendable { let track: AVAssetTrack }

private final class ResultBox<T: Sendable>: @unchecked Sendable { var result: Result<T, Error>? }

struct PCMTimeline {
  struct Placement: Equatable {
    var skip: Int
    var silence: Int
    var take: Int
  }

  let length: Int
  var position: Int

  mutating func place(first: Int, count: Int) -> Placement? {
    guard count > 0, first < length else { return nil }
    let skip = max(0, position - first)
    let silence = max(0, first - position)
    let take = min(count - skip, length - (first + skip))
    guard skip < count, take > 0 else { return nil }
    position += silence + take
    return Placement(skip: skip, silence: silence, take: take)
  }
}

final class VideoAudioTrack: @unchecked Sendable {
  private static let rate = Double(AudioWindow.sampleRate)
  private let asset: AVURLAsset
  private let track: AVAssetTrack
  private let origin: CMTime
  let duration: Double
  let sampleCount: Int

  static func sampleCount(duration: Double) throws -> Int {
    guard duration.isFinite, duration > 0 else {
      throw AppFailure("audio.the-file-contains-no-audio")
    }
    guard duration <= Double(FileTranscript.maximumSeconds) else {
      throw AppFailure("audio.choose-a-recording-no-longer")
    }
    return Int(ceil(duration * rate))
  }

  init(url: URL, logTracks: Bool = false) throws {
    let asset = AVURLAsset(url: url)
    let selected: (track: TrackBox, count: Int, enabled: Int, range: CMTimeRange)
    do {
      selected = try Self.blocking {
        let found = try await MediaAudioFile.selectTrack(
          protected: { try await asset.load(.hasProtectedContent) },
          tracks: {
            var result: [(track: AVAssetTrack, enabled: Bool)] = []
            for track in try await asset.loadTracks(withMediaType: .audio) {
              result.append((track, try await track.load(.isEnabled)))
            }
            return result
          })
        let range = try await found.track.load(.timeRange)
        return (TrackBox(track: found.track), found.count, found.enabled, range)
      }
    } catch let failure as AppFailure {
      throw failure
    } catch {
      throw AppFailure("audio.could-not-read-the-video")
    }
    if logTracks {
      DiagnosticLog.shared.event(
        "file", "audio_tracks", "count=\(selected.count) enabled=\(selected.enabled)")
    }
    guard selected.range.start.isNumeric, selected.range.start.seconds.isFinite else {
      throw AppFailure("audio.could-not-read-the-video")
    }
    let seconds = selected.range.duration.seconds
    sampleCount = try Self.sampleCount(duration: seconds)
    self.asset = asset
    track = selected.track.track
    origin = selected.range.start
    duration = seconds
  }

  private static func blocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws
    -> T
  {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
      done.signal()
    }
    done.wait()
    return try box.result!.get()
  }

  func stream(from start: Int = 0) throws -> VideoAudioStream {
    try VideoAudioStream(
      asset: asset, track: track, origin: origin, start: start, length: sampleCount)
  }

  func read(_ range: Range<Int>, session: RecognitionSession) throws -> [Float] {
    if session.cancelled { throw CancellationError() }
    let stream = try stream(from: range.lowerBound)
    defer { stream.stop() }
    var samples: [Float] = []
    while samples.count < range.count {
      if session.cancelled { throw CancellationError() }
      guard let piece = try stream.next() else { break }
      samples.append(contentsOf: piece.prefix(range.count - samples.count))
    }
    if session.cancelled { throw CancellationError() }
    return samples
  }
}

final class VideoAudioStream {
  static let silenceBlock = 16_384
  static let tolerance = 32
  static let cutOff = AudioWindow.sampleRate / 2

  static func samplePosition(of timestamp: CMTime, origin: CMTime) -> Double {
    (CMTimeSubtract(timestamp, origin).seconds * Double(AudioWindow.sampleRate)).rounded()
  }

  static func readRange(origin: CMTime, start: Int, length: Int) -> CMTimeRange {
    let rate = Int32(AudioWindow.sampleRate)
    return CMTimeRange(
      start: CMTimeAdd(origin, CMTime(value: Int64(start), timescale: rate)),
      duration: CMTime(value: Int64(length - start), timescale: rate))
  }

  private let reader: AVAssetReader
  private let output: AVAssetReaderTrackOutput
  private let origin: CMTime
  private var timeline: PCMTimeline
  private var silence = 0
  private var held: [Float] = []
  private var delivered = false

  init(asset: AVURLAsset, track: AVAssetTrack, origin: CMTime, start: Int, length: Int) throws {
    let rate = Int32(AudioWindow.sampleRate)
    do { reader = try AVAssetReader(asset: asset) } catch {
      throw AppFailure("audio.could-not-read-the-video")
    }
    output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(rate),
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
      ])
    output.alwaysCopiesSampleData = false
    self.origin = origin
    timeline = PCMTimeline(length: length, position: start)
    guard start < length, reader.canAdd(output) else {
      throw AppFailure("audio.could-not-read-the-video")
    }
    reader.add(output)
    reader.timeRange = Self.readRange(origin: origin, start: start, length: length)
    guard reader.startReading() else { throw AppFailure("audio.could-not-read-the-video") }
  }

  deinit { reader.cancelReading() }

  func stop() { reader.cancelReading() }

  func next() throws -> [Float]? {
    do { return try step() } catch {
      reader.cancelReading()
      throw error
    }
  }

  private func step() throws -> [Float]? {
    if silence > 0 {
      let count = min(silence, Self.silenceBlock)
      silence -= count
      return [Float](repeating: 0, count: count)
    }
    if !held.isEmpty {
      defer { held = [] }
      return held
    }
    while let buffer = output.copyNextSampleBuffer() {
      guard let block = CMSampleBufferGetDataBuffer(buffer) else {
        throw AppFailure("audio.could-not-read-the-video")
      }
      let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
      let scaled = Self.samplePosition(
        of: CMSampleBufferGetPresentationTimeStamp(buffer), origin: origin)
      let first = scaled.isFinite ? scaled : Double(timeline.position)
      guard abs(first) < Double(Int.max / 4),
        let place = timeline.place(first: Int(first), count: count)
      else { continue }
      var samples = [Float](repeating: 0, count: count)
      let status = samples.withUnsafeMutableBytes {
        CMBlockBufferCopyDataBytes(
          block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
          destination: $0.baseAddress!)
      }
      guard status == kCMBlockBufferNoErr else {
        throw AppFailure("audio.could-not-read-the-video")
      }
      held = Array(samples[place.skip..<(place.skip + place.take)])
      delivered = true
      silence = place.silence
      return try step()
    }
    if reader.status == .failed { throw AppFailure("audio.could-not-read-the-video") }
    let missing = timeline.length - timeline.position
    if missing > Self.tolerance, !delivered || missing > Self.cutOff {
      throw AppFailure("audio.could-not-read-the-video")
    }
    if missing > Self.tolerance {
      DiagnosticLog.shared.event("file", "audio_short_end", "missing=\(missing)")
    }
    return nil
  }
}
