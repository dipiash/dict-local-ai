import DictApplication
import Foundation

@MainActor
enum MeetingFileReplay {
  struct Outcome {
    var feedSeconds: Double
    var finishSeconds: Double
    var result: Result<Void, Error>
  }

  private final class FailureBox { var message: String? }

  struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  static func run(
    system: URL, ownVoice: URL?, tracks: MeetingTracks,
    systemPace: @escaping @Sendable () async -> Void = {},
    ownVoicePace: @escaping @Sendable () async -> Void = {}
  ) async throws -> Outcome {
    let began = ProcessInfo.processInfo.systemUptime
    let systemRoute = MeetingAudioRoute(pipeline: tracks.system, audio: nil)
    try await play(system, pace: systemPace, tracks: tracks) { samples, time in
      systemRoute.receive(samples, at: time)
    }
    if let ownVoice, let pipeline = tracks.ownVoice {
      let route = MeetingAudioRoute(pipeline: pipeline, audio: nil)
      try await play(ownVoice, pace: ownVoicePace, tracks: tracks) { samples, time in
        route.receive(samples, at: time)
      }
    }
    let finishing = ProcessInfo.processInfo.systemUptime
    let result: Result<Void, Error> = await withCheckedContinuation { continuation in
      tracks.finish { continuation.resume(returning: $0) }
    }
    let finished = ProcessInfo.processInfo.systemUptime
    return Outcome(
      feedSeconds: finishing - began, finishSeconds: finished - finishing, result: result)
  }

  private static func play(
    _ url: URL, pace: @escaping @Sendable () async -> Void, tracks: MeetingTracks,
    deliver: @escaping @Sendable ([Float], TimeInterval) -> Void
  ) async throws {
    let replay = FileReplayCapture(url: url, pace: pace)
    let box = FailureBox()
    replay.onSamples = deliver
    replay.onFailure = { box.message = $0 }
    try await replay.start()
    await replay.waitUntilDelivered()
    await replay.stop()
    if let message = box.message {
      tracks.cancel()
      throw Failure(message: message)
    }
  }
}
