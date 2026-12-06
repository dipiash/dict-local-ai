import XCTest

final class FaultInjectionSupportTests: IsolatedTestCase {
  func testFillWritesNothingAndFailsWhenTheMountPointIsAPlainFolder() throws {
    try TinyVolume.with { volume in
      try volume.detach()
      XCTAssertTrue(FileManager.default.fileExists(atPath: volume.mount.path))

      XCTAssertThrowsError(try volume.fill()) { error in
        XCTAssertTrue("\(error)".contains("not the image volume"), "\(error)")
      }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.mount.path), [])
    }
  }

  func testFillStaysInsideTheImageAndLeavesTheRequestedRoom() throws {
    try TinyVolume.with { volume in
      try volume.fill(leaving: 100_000)
      let free = try XCTUnwrap(volume.freeBytes)
      XCTAssertGreaterThan(free, 90_000)
      XCTAssertLessThan(free, 140_000)
      let filler = volume.mount.appendingPathComponent("filler.bin")
      let size = try XCTUnwrap(
        FileManager.default.attributesOfItem(atPath: filler.path)[.size] as? Int)
      XCTAssertLessThanOrEqual(size, 3 * 1_048_576)
    }
  }
}
