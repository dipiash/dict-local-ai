import DictApplication
import DictCore
import DictStorage
import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

@MainActor
final class VoiceImportRealPathTests: IsolatedTestCase {
  private final class Saver: VoiceSampleSaving, Sendable {
    let count = Mutex(0)
    func save(
      _ accepted: VoiceEnrollmentGate.Accepted, for person: UUID, isSelf: Bool, locale: String,
      source: SampleSource
    ) throws { count.withLock { $0 += 1 } }
  }

  private func speak(_ voice: String, _ text: String, to url: URL) throws {
    let aiff = url.deletingPathExtension().appendingPathExtension("aiff")
    for arguments in [
      ["-v", voice, "-o", aiff.path, text],
      ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, url.path],
    ] {
      let process = Process()
      process.executableURL = URL(
        fileURLWithPath: arguments[0] == "-v" ? "/usr/bin/say" : "/usr/bin/afconvert")
      process.arguments = arguments
      try process.run()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
    }
  }

  private static func wav(_ samples: [Float]) -> Data {
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    let bytes = UInt32(samples.count * 2)
    data.append(contentsOf: Array("RIFF".utf8))
    put(36 + bytes)
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    put(UInt32(16))
    put(UInt16(1))
    put(UInt16(1))
    put(UInt32(16_000))
    put(UInt32(32_000))
    put(UInt16(2))
    put(UInt16(16))
    data.append(contentsOf: Array("data".utf8))
    put(bytes)
    for sample in samples { put(Int16(max(-32_768, min(32_767, (sample * 32_768).rounded())))) }
    return data
  }

  func testCleanInstallThenImportOfCleanMixedAndLongFiles() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["DICT_LIVE_VOICE_MODELS"] == "1")
    let data = Paths.data
    try XCTSkipIf(
      data.standardizedFileURL.path == Paths.root.standardizedFileURL.path,
      "needs an isolated DICT_DATA_DIR")
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      try? FileManager.default.removeItem(at: HuggingFaceModels.installationsRoot(.voice))
      try? FileManager.default.removeItem(at: HuggingFaceModels.receiptURL(.voice))
      try? FileManager.default.removeItem(at: work)
    }
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
    let setup = ModelSetup(
      environment: HuggingFaceModelEnvironment(
        recognizer: RecognitionService(), bundledResources: resources))
    _ = try await setup.install(.voice) { _ in }
    XCTAssertNotNil(VoiceProfileModel.verifiedDirectory())

    let text =
      "The quick brown fox jumps over the lazy dog. Yesterday we walked along the river, and the weather was warm and calm. Please read this sentence slowly and clearly. The library opens at nine in the morning and closes late in the evening. "
    try speak("Samantha", text + text, to: work.appendingPathComponent("clean.wav"))
    try speak("Samantha", text, to: work.appendingPathComponent("a.wav"))
    try speak("Fred", text, to: work.appendingPathComponent("b.wav"))
    try speak(
      "Samantha", String(repeating: text, count: 6), to: work.appendingPathComponent("long.wav"))
    let reader = AudioFileSampleReader()
    let a = try reader.samples(at: work.appendingPathComponent("a.wav"))
    let b = try reader.samples(at: work.appendingPathComponent("b.wav"))
    let mixed = Array(a.prefix(a.count * 2 / 3)) + Array(b.prefix(a.count / 3))
    try Self.wav(mixed).write(to: work.appendingPathComponent("mixed.wav"))

    let saver = Saver()
    let model = VoiceSampleImportModel(
      saver: saver, makeAnalyzer: { try VoiceSampleAnalyzer.live() }, onSaved: {})
    model.begin(person: UUID(), name: "Test", isSelf: false)
    model.choose(["clean", "mixed", "long"].map { work.appendingPathComponent("\($0).wav") })
    await model.importFiles(consented: true)
    guard case .done(let results) = model.phase else { return XCTFail("\(model.phase)") }
    print("REALPATH", results.map { "\($0.name) \($0.outcome) \($0.note ?? "-")" })
    XCTAssertEqual(results[0].outcome, .saved)
    XCTAssertEqual(
      results[1].outcome,
      .refused(VoiceSampleImportModel.message(for: .severalVoices)))
    XCTAssertEqual(results[2].outcome, .saved)
    XCTAssertEqual(results[2].note, L10n.text("people.import-first-60-seconds"))
    XCTAssertEqual(saver.count.withLock { $0 }, 2)
  }
}
