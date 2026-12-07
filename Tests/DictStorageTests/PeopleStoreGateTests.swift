import Foundation

#if os(macOS)
  import DictCore
  import XCTest

  @testable import DictStorage

  final class PeopleStoreGateTests: XCTestCase {
    private func windows(_ axis: Int, count: Int) -> [[Float]] {
      (0..<count).map { i in
        var v = [Float](repeating: 0.02 * Float(i), count: 4)
        v[axis] = 1
        return v
      }
    }

    private func candidate(_ windows: [[Float]], seconds: Double) -> VoiceEnrollmentGate.Candidate {
      .init(
        modelID: PeopleFixture.model.modelID, segments: [.init(start: 0, end: seconds)],
        windowStarts: (0..<windows.count).map { $0 * 16_000 }, windowVectors: windows,
        signal: .init(clippedShare: 0, quietShare: 0.1))
    }

    func testOnlyAcceptedSampleIsStoredAndRefusalsLeaveNothing() throws {
      let fixture = try PeopleFixture()
      let store = try fixture.people()
      let person = try store.createPerson(name: "Gate")
      let model = PeopleFixture.model
      let gate = VoiceEnrollmentGate(modelID: model.modelID, dimension: model.dimension)
      let consent = ConsentStatement(
        statementVersion: "1", locale: "en", subject: .selfPerson, scope: "test")

      for bad in [
        candidate(windows(0, count: 5), seconds: 2),
        candidate(windows(0, count: 3) + windows(1, count: 3), seconds: 10),
      ] {
        if case .accepted = gate.evaluate(bad) { XCTFail("A bad sample was accepted") }
      }
      XCTAssertTrue(try store.samples(of: person.id).isEmpty)

      let clean = candidate(windows(0, count: 5), seconds: 10)
      guard case .accepted(let accepted) = gate.evaluate(clean) else {
        return XCTFail("A clean sample was refused")
      }
      let record = try store.addSample(
        person: person.id, accepted: accepted, source: .microphone, consent: consent)
      XCTAssertEqual(record.netSpeechSeconds, 10, accuracy: 1e-9)
      XCTAssertEqual(try store.samples(of: person.id).count, 1)
      XCTAssertEqual(try store.vector(of: record.id).count, PeopleFixture.model.dimension)
    }

    func testOnlyTheGateVerdictIsAPublicWayToWriteASample() throws {
      let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/DictStorage")
      let files = try XCTUnwrap(FileManager.default.enumerator(atPath: sources.path))
      var publicWriters: [String] = []
      var declarations = 0
      for case let name as String in files where name.hasSuffix(".swift") {
        let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
          .split(separator: "\n").map { line in line.components(separatedBy: "//")[0] }
          .joined(separator: " ")
        let pattern = "[^{};]*\\bfunc\\s+addSample\\s*\\("
        let declaration = try NSRegularExpression(pattern: pattern)
        let publicExtension =
          text.range(of: "public\\s+extension\\s+PeopleStore", options: .regularExpression) != nil
        let range = NSRange(text.startIndex..., in: text)
        let found = declaration.matches(in: text, range: range)
        declarations += found.count
        let isPublic = found.contains {
          String(text[Range($0.range, in: text)!]).contains("public")
        }
        if !found.isEmpty, isPublic || publicExtension { publicWriters.append(name) }
      }
      XCTAssertGreaterThanOrEqual(declarations, 2, "The scan found no declarations; it is broken")
      XCTAssertEqual(publicWriters, ["PeopleStore+Gate.swift"])
      let gateFile = try String(
        contentsOf: sources.appendingPathComponent("PeopleStore+Gate.swift"), encoding: .utf8)
      XCTAssertTrue(gateFile.contains("accepted: VoiceEnrollmentGate.Accepted"))
      XCTAssertFalse(gateFile.contains("vector: [Float]"))
    }
  }
#endif
