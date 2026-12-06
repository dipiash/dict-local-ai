import CryptoKit
import DictApplication
import Foundation
import XCTest

@testable import DictLocalAI

final class VoiceModelManifestTests: IsolatedTestCase {
  func testRevisionAndRepositoryArePinned() async throws {
    let revision = try await HuggingFaceModels.revision(for: .voice)
    XCTAssertEqual(revision, "7eab74f3463c736418d0eb10296261ae581146c9")
    XCTAssertEqual(revision.count, 40)
    XCTAssertEqual(ManagedModel.voice.repository, "FluidInference/speaker-diarization-coreml")
    XCTAssertEqual(VoiceProfileModel.revision, revision)
  }

  func testEveryFileHasASha256() {
    for folder in VoiceModelManifest.bundles {
      XCTAssertEqual(
        Set(folder.files.keys),
        [
          "analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil",
          "weights/weight.bin",
        ])
      for digest in folder.files.values {
        XCTAssertEqual(digest.count, 64)
        XCTAssertTrue(digest.allSatisfy { $0.isHexDigit && !$0.isUppercase })
      }
    }
    XCTAssertEqual(VoiceModelManifest.expectedDigests.count, 10)
    XCTAssertEqual(
      VoiceProfileModel.weightsSHA256, VoiceModelManifest.embedding.files["weights/weight.bin"])
  }

  func testInstallationPathIsUnderTheVerifiedRoot() {
    XCTAssertEqual(
      HuggingFaceModels.installationsRoot(.voice, environment: [:]).path,
      Paths.root.appendingPathComponent("Models/Verified/voice").path)
  }

  func testShippedVadMatchesTheManifest() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Resources/Models/\(VoiceModelManifest.vad.folder)")
    for (name, digest) in VoiceModelManifest.vad.files {
      let data = try Data(contentsOf: root.appendingPathComponent(name))
      let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
      XCTAssertEqual(actual, digest, name)
    }
  }

  func testReceiptIsRefusedWhenAFileDiffersFromTheManifest() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("voice-receipt-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Resources/Models")
    for folder in VoiceModelManifest.bundles {
      let target = directory.appendingPathComponent(folder.folder)
      if folder.folder == VoiceModelManifest.vad.folder {
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
          at: resources.appendingPathComponent(folder.folder), to: target)
      } else {
        for name in folder.files.keys {
          let file = target.appendingPathComponent(name)
          try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try Data("changed".utf8).write(to: file)
        }
      }
    }
    XCTAssertThrowsError(
      try HuggingFaceModels.makeReceipt(
        .voice, revision: VoiceModelManifest.revision, directory: directory))
  }

  func testVoiceReceiptRevisionMustBeThePinnedOne() {
    let other = String(repeating: "b", count: 40)
    XCTAssertNotEqual(other, VoiceModelManifest.revision)
    XCTAssertTrue(HuggingFaceModels.pinned(.voice, VoiceModelManifest.revision))
    XCTAssertFalse(HuggingFaceModels.pinned(.voice, other))
    XCTAssertTrue(HuggingFaceModels.pinned(.ultra, other))
  }

  func testLiveInstallVerifiesEveryFile() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["DICT_LIVE_VOICE_MODELS"] == "1")
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
    try await HuggingFaceModels.download(
      .voice, revision: VoiceModelManifest.revision, to: directory, bundledResources: resources
    ) { _, _ in }
    let receipt = try HuggingFaceModels.makeReceipt(
      .voice, revision: VoiceModelManifest.revision, directory: directory)
    XCTAssertEqual(receipt.sha256, VoiceModelManifestTests.expected)
    let analyzer = try VoiceSampleAnalyzer.live(directory: directory)
    let silence = [Float](repeating: 0, count: 16_000)
    XCTAssertTrue(try analyzer.vad(silence).isEmpty)
  }

  private static var expected: [String: String] { VoiceModelManifest.expectedDigests }
}
