import XCTest
@testable import DictCore

final class PermissionRefreshPolicyTests: XCTestCase {
  func testStableIdleProbesAtBoundedIntervals() {
    var policy = PermissionRefreshPolicy()
    let probes = stride(from: 0.0, through: 3600.0, by: 2).filter {
      policy.shouldProbe(now: $0, force: false, stable: true)
    }
    XCTAssertEqual(probes.count, 61)
  }

  func testRecoveryAndExplicitRefresh() {
    var policy = PermissionRefreshPolicy()
    XCTAssertTrue(policy.shouldProbe(now: 0, force: false, stable: true))
    XCTAssertFalse(policy.shouldProbe(now: 2, force: false, stable: false))
    XCTAssertTrue(policy.shouldProbe(now: 6, force: false, stable: false))
    XCTAssertTrue(policy.shouldProbe(now: 7, force: true, stable: true))
    XCTAssertFalse(policy.shouldProbe(now: 8, force: false, stable: true))
    XCTAssertTrue(policy.shouldProbe(now: 1, force: false, stable: true))
  }
}
