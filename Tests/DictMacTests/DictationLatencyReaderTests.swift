import DictCore
import Foundation
import XCTest

@testable import DictLocalAI

final class DictationLatencyReaderTests: IsolatedTestCase {
  private func writeFloatWAV(_ samples: [Float], to url: URL) throws {
    var data = Data()
    func put<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    let bytes = UInt32(samples.count * 4)
    data.append(contentsOf: Array("RIFF".utf8))
    put(36 + bytes)
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    put(UInt32(16))
    put(UInt16(3))
    put(UInt16(1))
    put(UInt32(16_000))
    put(UInt32(64_000))
    put(UInt16(4))
    put(UInt16(32))
    data.append(contentsOf: Array("data".utf8))
    put(bytes)
    for sample in samples { put(sample.bitPattern) }
    try data.write(to: url)
  }

  func testTheBenchReadsTheSame16BitValuesAsLiveDictation() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let samples = (0..<4_000).map { Float(sin(Double($0) / 7)) * 0.1234567 }
    try writeFloatWAV(samples, to: url)
    let raw = try AudioFileReader(url: url).read(0..<samples.count, session: RecognitionSession())
    XCTAssertNotEqual(raw, PCM16.roundTrip(raw), "the fixture must hold values that 16 bits change")
    let bench = DictationLatencyMeasurement.BlockReader(try AudioFileReader(url: url))
    XCTAssertEqual(try bench.chunk(at: 0, count: 4_000), PCM16.roundTrip(raw))
  }
}
