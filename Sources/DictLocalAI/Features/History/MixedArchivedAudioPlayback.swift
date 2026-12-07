import AVFoundation
import DictCore

@MainActor
final class MixedArchivedAudioPlayback: NSObject, ArchivedAudioPlayback {
  private let player: AVPlayer
  private let item: AVPlayerItem
  private let totalDuration: TimeInterval
  private let observers = Observers()
  var onFinish: (() -> Void)?

  init(system: URL, microphone: URL, intervals: [ClosedRange<Double>]) throws {
    let mix = try Self.blockingMake(system: system, microphone: microphone, intervals: intervals)
    item = mix.playerItem()
    player = AVPlayer(playerItem: item)
    totalDuration = mix.duration
    super.init()
  }

  private final class Observers {
    var tokens: [NSObjectProtocol] = []
    func removeAll() {
      tokens.forEach(NotificationCenter.default.removeObserver)
      tokens = []
    }
    deinit { removeAll() }
  }

  private nonisolated static func blockingMake(
    system: URL, microphone: URL, intervals: [ClosedRange<Double>]
  ) throws -> MeetingAudioMix {
    final class Box: @unchecked Sendable { var result: Result<MeetingAudioMix, Error>? }
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      do {
        box.result = .success(
          try await MeetingAudioMix.make(
            system: system, microphone: microphone, intervals: intervals))
      } catch {
        box.result = .failure(error)
      }
      done.signal()
    }
    done.wait()
    return try box.result!.get()
  }

  var currentTime: TimeInterval {
    get {
      let seconds = player.currentTime().seconds
      return seconds.isFinite ? max(0, seconds) : 0
    }
    set {
      player.seek(
        to: CMTime(seconds: newValue, preferredTimescale: 16_000), toleranceBefore: .zero,
        toleranceAfter: .zero)
    }
  }

  var duration: TimeInterval { totalDuration }
  var observerCount: Int { observers.tokens.count }

  func start() -> Bool {
    observeEnd()
    player.play()
    return true
  }

  func observeEnd() {
    guard observers.tokens.isEmpty else { return }
    for name in [
      AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification,
    ] {
      observers.tokens.append(
        NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) {
          [weak self] _ in
          MainActor.assumeIsolated {
            self?.stop()
            self?.onFinish?()
          }
        })
    }
  }

  func stop() {
    observers.removeAll()
    player.pause()
    player.replaceCurrentItem(with: nil)
  }
}
