import DictCore
import Foundation
import Synchronization

struct OwnerVoiceReference: Sendable {
  let vectors: [[Float]]
  let makeVoice: @Sendable () throws -> SpeakerTurnVoice

  func matcher() throws -> VoiceProfileMatcher {
    try VoiceProfileMatcher(profiles: [.init(label: "owner", vectors: vectors)])
  }
}

final class SpeechAudioStore: Sendable {
  private struct Chunk {
    let start: Int
    let count: Int
    let offset: Int
  }
  private struct State {
    var handle: FileHandle?
    var chunks: [Chunk] = []
    var written = 0
    var failed = false
  }
  private static let rate = Double(AudioWindow.sampleRate)
  let url: URL
  private let state = Mutex(State())

  private static let prefix = "dictlocalai-speech-"

  init(
    directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "DictLocalAI-speech", isDirectory: true)
  ) {
    try? FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    Self.removeLeftovers(in: directory)
    url = directory.appendingPathComponent("\(Self.prefix)\(UUID().uuidString).pcm")
  }

  deinit { discard() }

  private static func removeLeftovers(in directory: URL, olderThan age: TimeInterval = 6 * 3_600) {
    let manager = FileManager.default
    guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return }
    for name in names where name.hasPrefix(prefix) {
      let file = directory.appendingPathComponent(name)
      let modified = (try? manager.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
      if let modified, Date().timeIntervalSince(modified) > age {
        try? manager.removeItem(at: file)
      }
    }
  }

  func discard() {
    state.withLock {
      try? $0.handle?.close()
      $0.handle = nil
      $0.chunks.removeAll()
      $0.failed = true
    }
    try? FileManager.default.removeItem(at: url)
  }

  var storedSamples: Int { state.withLock { $0.written } }

  var chunkCount: Int { state.withLock { $0.chunks.count } }

  func add(_ samples: ArraySlice<Float>, at time: Double) {
    guard !samples.isEmpty else { return }
    let values = samples.map { Int16(max(-32_768, min(32_767, ($0 * 32_768).rounded()))) }
    let data = values.withUnsafeBytes { Data($0) }
    state.withLock { value in
      guard !value.failed else { return }
      do {
        if value.handle == nil {
          guard
            FileManager.default.createFile(
              atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
          else { throw CocoaError(.fileWriteUnknown) }
          value.handle = try FileHandle(forUpdating: url)
        }
        try value.handle?.seekToEnd()
        try value.handle?.write(contentsOf: data)
      } catch {
        value.failed = true
        DiagnosticLog.shared.event(
          "microphone-speakers", "speech_store_failed", "error_type=\(type(of: error))")
        return
      }
      let chunk = Chunk(
        start: Int((time * Self.rate).rounded()), count: samples.count, offset: value.written)
      value.written += samples.count
      if let last = value.chunks.last, chunk.start < last.start {
        let index = value.chunks.firstIndex { $0.start > chunk.start } ?? value.chunks.count
        value.chunks.insert(chunk, at: index)
      } else {
        value.chunks.append(chunk)
      }
    }
  }

  func samples(from start: Double, to end: Double) -> [Float] {
    let first = Int((start * Self.rate).rounded())
    let last = Int((end * Self.rate).rounded())
    return state.withLock { value in
      var low = 0
      var high = value.chunks.count
      while low < high {
        let middle = (low + high) / 2
        if value.chunks[middle].start + value.chunks[middle].count > first {
          high = middle
        } else {
          low = middle + 1
        }
      }
      var joined: [Float] = []
      var index = low
      while index < value.chunks.count, value.chunks[index].start < last {
        let chunk = value.chunks[index]
        index += 1
        let from = max(first, chunk.start) - chunk.start
        let to = min(last, chunk.start + chunk.count) - chunk.start
        guard from < to, let handle = value.handle else { continue }
        do {
          try handle.seek(toOffset: UInt64((chunk.offset + from) * 2))
          guard let data = try handle.read(upToCount: (to - from) * 2),
            data.count == (to - from) * 2
          else { continue }
          data.withUnsafeBytes { raw in
            joined.append(
              contentsOf: raw.bindMemory(to: Int16.self).lazy.map {
                Float(Int16(littleEndian: $0)) / 32_768
              })
          }
        } catch { continue }
      }
      return joined
    }
  }
}
