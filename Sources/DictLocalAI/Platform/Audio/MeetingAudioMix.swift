import AVFoundation
import DictCore

struct MeetingAudioMix: @unchecked Sendable {
  let composition: AVMutableComposition
  let audioMix: AVAudioMix
  let duration: Double
  let intervals: [ClosedRange<Double>]
  let inputs: [URL]

  struct Failure: Error {}
  struct Rejected: Error { let message: String }

  static func make(
    system: URL, microphone: URL, intervals: [ClosedRange<Double>]
  ) async throws -> MeetingAudioMix {
    let systemAsset = AVURLAsset(url: system)
    let microphoneAsset = AVURLAsset(url: microphone)
    guard let systemTrack = try await systemAsset.loadTracks(withMediaType: .audio).first,
      let microphoneTrack = try await microphoneAsset.loadTracks(withMediaType: .audio).first
    else { throw Failure() }
    let systemDuration = try await systemAsset.load(.duration)
    let microphoneDuration = try await microphoneAsset.load(.duration)
    guard systemDuration.isNumeric, systemDuration > .zero,
      microphoneDuration.isNumeric, microphoneDuration > .zero
    else { throw Failure() }
    let composition = AVMutableComposition()
    guard
      let systemOut = composition.addMutableTrack(
        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
      let microphoneOut = composition.addMutableTrack(
        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw Failure() }
    try systemOut.insertTimeRange(
      CMTimeRange(start: .zero, duration: systemDuration), of: systemTrack, at: .zero)
    let inserted = min(systemDuration, microphoneDuration)
    try microphoneOut.insertTimeRange(
      CMTimeRange(start: .zero, duration: inserted), of: microphoneTrack, at: .zero)
    let heard = MicrophonePlayback.clamped(intervals, to: inserted.seconds)
    let parameters = AVMutableAudioMixInputParameters(track: microphoneOut)
    apply(heard, to: parameters)
    let mix = AVMutableAudioMix()
    mix.inputParameters = [parameters]
    guard try await composition.load(.isPlayable) else { throw Failure() }
    return MeetingAudioMix(
      composition: composition, audioMix: mix, duration: systemDuration.seconds, intervals: heard,
      inputs: [system, microphone])
  }

  private static func apply(
    _ intervals: [ClosedRange<Double>], to parameters: AVMutableAudioMixInputParameters
  ) {
    parameters.setVolume(0, at: .zero)
    for interval in intervals {
      let ramp = min(MicrophonePlayback.fade, (interval.upperBound - interval.lowerBound) / 2)
      parameters.setVolumeRamp(
        fromStartVolume: 0, toEndVolume: 1,
        timeRange: range(interval.lowerBound, interval.lowerBound + ramp))
      parameters.setVolumeRamp(
        fromStartVolume: 1, toEndVolume: 0,
        timeRange: range(interval.upperBound - ramp, interval.upperBound))
    }
  }

  private static func range(_ start: Double, _ end: Double) -> CMTimeRange {
    CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: 16_000),
      end: CMTime(seconds: end, preferredTimescale: 16_000))
  }

  @MainActor
  func playerItem() -> AVPlayerItem {
    let item = AVPlayerItem(asset: composition)
    item.audioMix = audioMix
    return item
  }

  func export(to url: URL) async throws {
    let mix = self
    try await Task.detached { try mix.publish(to: url, write: mix.writeFile) }.value
  }

  func publish(to url: URL, write: (URL) throws -> Void) throws {
    let target = url.standardizedFileURL
    try checkTarget(target)
    let folder = target.deletingLastPathComponent()
    var template = Array(folder.appendingPathComponent(".mix-XXXXXX").path.utf8CString)
    guard mkdtemp(&template) != nil else { throw Failure() }
    let temporaryFolder = URL(fileURLWithPath: String(cString: template))
    defer { try? FileManager.default.removeItem(at: temporaryFolder) }
    let temporary = temporaryFolder.appendingPathComponent("mix.m4a")
    try write(temporary)
    guard rename(temporary.path, target.path) == 0 else { throw Failure() }
  }

  private func checkTarget(_ target: URL) throws {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    if manager.fileExists(atPath: target.path, isDirectory: &isDirectory) {
      guard !isDirectory.boolValue else { throw Rejected(message: "The output path is a folder.") }
    }
    let resolved = target.resolvingSymlinksInPath().path
    for input in inputs {
      let same = input.resolvingSymlinksInPath().path == resolved || Self.sameFile(input, target)
      guard !same else {
        throw Rejected(message: "The output path is one of the input files.")
      }
    }
  }

  private static func sameFile(_ first: URL, _ second: URL) -> Bool {
    var one = stat()
    var two = stat()
    guard stat(first.path, &one) == 0, stat(second.path, &two) == 0 else { return false }
    return one.st_dev == two.st_dev && one.st_ino == two.st_ino
  }

  private func writeFile(to url: URL) throws {
    let reader = try AVAssetReader(asset: composition)
    let output = AVAssetReaderAudioMixOutput(
      audioTracks: composition.tracks(withMediaType: .audio),
      audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(AudioWindow.sampleRate),
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
      ])
    output.audioMix = audioMix
    guard reader.canAdd(output) else { throw Failure() }
    reader.add(output)
    let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
    let input = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: Double(AudioWindow.sampleRate),
        AVNumberOfChannelsKey: 1, AVEncoderBitDepthHintKey: 16,
      ])
    guard writer.canAdd(input) else { throw Failure() }
    writer.add(input)
    guard reader.startReading(), writer.startWriting() else {
      throw reader.error ?? writer.error ?? Failure()
    }
    writer.startSession(atSourceTime: .zero)
    while let buffer = output.copyNextSampleBuffer() {
      while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
      guard input.append(buffer) else { throw writer.error ?? Failure() }
    }
    if reader.status == .failed { throw reader.error ?? Failure() }
    input.markAsFinished()
    let finished = DispatchSemaphore(value: 0)
    writer.finishWriting { finished.signal() }
    finished.wait()
    guard writer.status == .completed else { throw writer.error ?? Failure() }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}
