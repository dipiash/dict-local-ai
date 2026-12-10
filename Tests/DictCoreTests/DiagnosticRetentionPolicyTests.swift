import DictCore
import Foundation
import XCTest

final class DiagnosticRetentionPolicyTests: XCTestCase {
  func testRetentionKeepsNewestWithinBudgetAndIgnoresUnrelatedFiles() {
    let now = Date(timeIntervalSince1970: 4_000_000)
    let newest = "session-20000101-000003-3.log"
    let older = "session-20000101-000002-2.log"
    let expired = "session-20000101-000001-1.log"
    let entries: [DiagnosticRetentionPolicy.Entry] = [
      .init(name: expired, bytes: 1, modified: now.addingTimeInterval(-31 * 86_400)),
      .init(name: newest, bytes: 8, modified: now),
      .init(name: older, bytes: 4, modified: now.addingTimeInterval(-1)),
      .init(name: "unattended-report.json", bytes: 100, modified: now),
    ]
    XCTAssertEqual(
      DiagnosticRetentionPolicy.removals(entries, now: now, maxBytes: 10), [older, expired])
  }

  func testOnlyRecognizedPositiveSessionPIDsAreEligible() {
    XCTAssertEqual(DiagnosticRetentionPolicy.sessionPID("session-20000101-000000-42.log"), 42)
    XCTAssertEqual(
      DiagnosticRetentionPolicy.sessionPID("session-20000101-000000-42-r000001.log"), 42)
    for name in [
      "session-20000101-000000-0.log", "session-other.log", "notes.log",
      "session-20000101-000000-42-r000000.log", "session-20000101-000000-42-other.log",
    ] {
      XCTAssertNil(DiagnosticRetentionPolicy.sessionPID(name))
    }
  }
}
