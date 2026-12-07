import DictApplication
import DictCore
import Foundation
import Synchronization

final class MeetingAudioRoute: Sendable {
  private let pipeline: any MeetingRecognizingPipeline
  private let audio: HistoryAudioFile?
  private let silence = Mutex(SilentAudioMonitor())
  private let onSilence: @Sendable (SilentAudioMonitor.Event) -> Void

  init(
    pipeline: any MeetingRecognizingPipeline, audio: HistoryAudioFile?,
    onSilence: @escaping @Sendable (SilentAudioMonitor.Event) -> Void = { _ in }
  ) {
    self.pipeline = pipeline
    self.audio = audio
    self.onSilence = onSilence
  }

  var ongoingSilenceSeconds: Int { silence.withLock { $0.ongoingSilenceSeconds } }

  func receive(_ captured: [Float], at time: TimeInterval) {
    let samples = PCM16.roundTrip(captured)
    _ = pipeline.append(samples: samples, at: time)
    audio?.write(samples, at: time)
    if let event = silence.withLock({ $0.append(samples, at: time) }) { onSilence(event) }
  }
}
