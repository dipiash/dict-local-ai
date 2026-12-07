import AppKit
import SwiftUI
import XCTest

@testable import DictLocalAI

@MainActor
final class LivePreviewLinesTests: IsolatedTestCase {
  private func render(_ text: String) throws -> (png: Data, height: Int) {
    let renderer = ImageRenderer(
      content: LivePreviewLines(text: text).frame(width: 300).background(Color.white))
    renderer.scale = 1
    let image = try XCTUnwrap(renderer.cgImage)
    let png = try XCTUnwrap(
      NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    return (png, image.height)
  }

  func testAPhraseOfMoreThanTwoLinesShowsItsEndAndKeepsTheHeight() throws {
    let prefix = String(repeating: "lorem ipsum dolor sit amet ", count: 6)
    let alpha = try render(prefix + "alpha")
    let bravo = try render(prefix + "bravo")
    XCTAssertNotEqual(alpha.png, bravo.png)
    XCTAssertEqual(alpha.height, try render("short").height)
  }
}
