import DictApplication
import DictCore
import Foundation

@MainActor
final class FileReplayCapture: MeetingCapturing {
  static let tapSamples = 512
  private static let block = 60 * AudioWindow.sampleRate

  var onSamples: @Sendable ([Float], TimeInterval) -> Void = { _, _ in }
  var onFailure: @MainActor @Sendable (String) -> Void = { _ in }
  var onSystemAudioDetected: @MainActor @Sendable () -> Void = {}
  var ownVoiceMicrophone: String?
  var onOwnVoiceSamples: @Sendable ([Float], TimeInterval) -> Void = { _, _ in }
  var onOwnVoiceFailure: @MainActor @Sendable (String) -> Void = { _ in }
  private let url: URL
  private let tapSamples: Int
  private let pace: @Sendable () async -> Void
  private var feeding: Task<Void, Never>?

  init(
    url: URL, tapSamples: Int = FileReplayCapture.tapSamples,
    pace: @escaping @Sendable () async -> Void = {}
  ) {
    self.url = url
    self.tapSamples = max(1, tapSamples)
    self.pace = pace
  }

  func start() async throws {
    let reader = try AudioFileReader(url: url)
    let session = RecognitionSession()
    let rate = Double(AudioWindow.sampleRate)
    feeding = Task { @MainActor in
      do {
        var blockStart = 0
        while blockStart < reader.sampleCount, !Task.isCancelled {
          let blockEnd = min(blockStart + Self.block, reader.sampleCount)
          let samples = try reader.read(blockStart..<blockEnd, session: session)
          var offset = 0
          while offset < samples.count, !Task.isCancelled {
            let end = min(offset + tapSamples, samples.count)
            onSamples(Array(samples[offset..<end]), Double(blockStart + offset) / rate)
            await pace()
            offset = end
          }
          blockStart = blockEnd
        }
      } catch is CancellationError {
      } catch {
        onFailure(L10n.error(error))
      }
    }
  }

  func waitUntilDelivered() async { await feeding?.value }

  func stop() async {
    feeding?.cancel()
    await feeding?.value
    feeding = nil
  }
}
