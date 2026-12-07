import AVFoundation
import AudioToolbox
import CoreAudio
import DictApplication
import DictCore
import Synchronization

struct MicrophoneChoice {
  struct Input: Equatable {
    let uid: String
    let transport: AudioOutputIdentity.Transport
    let device: AudioDeviceID
  }

  enum Failure: String, Error {
    case bluetoothOutputWithoutBuiltIn = "bluetooth_output_without_built_in_microphone"
  }

  static func reason(of error: Error) -> String {
    (error as? Failure)?.rawValue ?? "start_failed"
  }

  static func choose(
    preferred: String, output: AudioOutputIdentity.Transport?, inputs: [Input]
  ) throws -> Input? {
    if !preferred.isEmpty {
      guard let selected = inputs.first(where: { $0.uid == preferred }) else {
        throw AppFailure("audio.the-selected-microphone-is-unavailable")
      }
      return selected
    }
    guard output == .bluetooth else { return nil }
    guard let builtIn = inputs.first(where: { $0.transport == .builtin }) else {
      throw Failure.bluetoothOutputWithoutBuiltIn
    }
    return builtIn
  }
}

final class MeetingMicrophoneCapture: @unchecked Sendable {
  private struct State {
    var onSamples: @Sendable ([Float], TimeInterval) -> Void = { _, _ in }
    var onFailure: @Sendable (String) -> Void = { _ in }
    var running = false
  }
  private let state = Mutex(State())
  private var engine: AVAudioEngine?
  private var observer: NSObjectProtocol?

  var onSamples: @Sendable ([Float], TimeInterval) -> Void {
    get { state.withLock { $0.onSamples } }
    set { state.withLock { $0.onSamples = newValue } }
  }
  var onFailure: @Sendable (String) -> Void {
    get { state.withLock { $0.onFailure } }
    set { state.withLock { $0.onFailure = newValue } }
  }

  func start(origin: Double, preferred: String) throws {
    stop()
    let microphones = AudioCapture.microphones().map {
      MicrophoneChoice.Input(
        uid: $0.id, transport: Self.transport(of: $0.device), device: $0.device)
    }
    let chosen = try MicrophoneChoice.choose(
      preferred: preferred, output: Self.defaultOutputTransport(), inputs: microphones)
    let engine = AVAudioEngine()
    let node = engine.inputNode
    if let chosen {
      guard let unit = node.audioUnit else { throw AppFailure("audio.could-not-connect-to-the") }
      var device = chosen.device
      let status = AudioUnitSetProperty(
        unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
        UInt32(MemoryLayout<AudioDeviceID>.size))
      guard status == noErr else { throw AppFailure("audio.could-not-connect-to-the") }
    }
    let source = node.outputFormat(forBus: 0)
    guard source.sampleRate > 0, source.channelCount > 0,
      let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioWindow.sampleRate), channels: 1,
        interleaved: false),
      let converter = AVAudioConverter(from: source, to: target)
    else { throw AppFailure("audio.the-microphone-is-not-ready") }
    state.withLock { $0.running = true }
    let conversion = Mutex(converter)
    node.installTap(onBus: 0, bufferSize: 4096, format: source) { [self] buffer, time in
      let samples = conversion.withLock { Self.convert(buffer, with: $0) }
      guard let samples, !samples.isEmpty else { return }
      let host = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
      let start = max(0, AVAudioTime.seconds(forHostTime: host) - origin)
      let deliver = state.withLock { $0.running ? $0.onSamples : nil }
      deliver?(samples, start)
    }
    observer = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { [self] _ in fail(L10n.text("audio.the-microphone-is-not-ready")) }
    self.engine = engine
    do {
      engine.prepare()
      try engine.start()
    } catch {
      stop()
      throw error
    }
    DiagnosticLog.shared.event(
      "meeting", "own_voice_started",
      "input=\(chosen.map { $0.transport.rawValue } ?? "default")")
  }

  func stop() {
    state.withLock { $0.running = false }
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    if let engine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
    }
    engine = nil
  }

  private func fail(_ message: String) {
    let report = state.withLock { value -> (@Sendable (String) -> Void)? in
      guard value.running else { return nil }
      value.running = false
      return value.onFailure
    }
    report?(message)
  }

  private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter)
    -> [Float]?
  {
    let capacity = AVAudioFrameCount(
      ceil(
        Double(buffer.frameLength) * converter.outputFormat.sampleRate / buffer.format.sampleRate)
        + 64)
    guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity)
    else { return nil }
    nonisolated(unsafe) let buffer = buffer
    nonisolated(unsafe) var supplied = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
      if supplied {
        status.pointee = .noDataNow
        return nil
      }
      supplied = true
      status.pointee = .haveData
      return buffer
    }
    guard error == nil, let channel = output.floatChannelData?[0] else { return nil }
    return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
  }

  private static func transport(of device: AudioObjectID) -> AudioOutputIdentity.Transport {
    var code: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &code)
    return .init(code: code)
  }

  private static func defaultOutputTransport() -> AudioOutputIdentity.Transport? {
    var device = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
      device != kAudioObjectUnknown
    else { return nil }
    return transport(of: device)
  }
}
