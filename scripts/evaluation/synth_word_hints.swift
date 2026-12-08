import AVFoundation
import Foundation

final class RangeCollector: NSObject, AVSpeechSynthesizerDelegate {
  var events: [[Int]] = []
  var produced: () -> Int = { 0 }
  func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange,
    utterance: AVSpeechUtterance
  ) {
    events.append([range.location, produced()])
  }
}

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
  FileHandle.standardError.write(Data("usage: synth_word_hints VOICE TEXTS_JSON OUT_DIR\n".utf8))
  exit(2)
}
let voiceName = arguments[1]
let outDir = URL(fileURLWithPath: arguments[3])
guard let voice = AVSpeechSynthesisVoice.speechVoices().first(where: { $0.name == voiceName })
else {
  FileHandle.standardError.write(Data("voice not found: \(voiceName)\n".utf8))
  exit(1)
}
let texts = try JSONDecoder().decode(
  [String].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

var clips: [[String: Any]] = []
var sampleRate = 0.0
for (index, text) in texts.enumerated() {
  let utterance =
    text.hasPrefix("<speak")
    ? (AVSpeechUtterance(ssmlRepresentation: text) ?? AVSpeechUtterance(string: text))
    : AVSpeechUtterance(string: text)
  utterance.voice = voice
  let synthesizer = AVSpeechSynthesizer()
  let collector = RangeCollector()
  synthesizer.delegate = collector
  var samples = [Float]()
  var markerCount = 0
  var finished = false
  collector.produced = { samples.count }
  synthesizer.write(
    utterance,
    toBufferCallback: { buffer in
      guard let pcm = buffer as? AVAudioPCMBuffer else { return }
      if pcm.frameLength == 0 {
        finished = true
        return
      }
      sampleRate = pcm.format.sampleRate
      if let channel = pcm.floatChannelData?[0] {
        samples += Array(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)))
      }
    },
    toMarkerCallback: { markers in markerCount += markers.count })
  let deadline = Date().addingTimeInterval(60)
  while !finished && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
  }
  RunLoop.current.run(until: Date().addingTimeInterval(0.2))
  guard finished else {
    FileHandle.standardError.write(Data("timeout on text \(index)\n".utf8))
    exit(1)
  }
  let name = String(format: "clip-%03d.f32", index)
  try Data(bytes: samples, count: samples.count * 4).write(to: outDir.appendingPathComponent(name))
  clips.append([
    "file": name, "samples": samples.count, "marker_events": markerCount,
    "range_events": collector.events,
  ])
}
let summary: [String: Any] = ["voice": voiceName, "sample_rate": sampleRate, "clips": clips]
try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
  .write(to: outDir.appendingPathComponent("hints.json"))
