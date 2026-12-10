import DictCore
import XCTest

final class WatchdogHeartbeatTests: XCTestCase {
  func testReportsOnceUntilHeartbeatRecovers() {
    var watchdog = WatchdogHeartbeat(now: 0)
    XCTAssertNil(watchdog.poll(now: 5))
    XCTAssertNil(watchdog.poll(now: 10))
    XCTAssertEqual(watchdog.poll(now: 15), 15)
    XCTAssertNil(watchdog.poll(now: 20))
    watchdog.beat(now: 21)
    XCTAssertNil(watchdog.poll(now: 25))
    XCTAssertNil(watchdog.poll(now: 30))
    XCTAssertEqual(watchdog.poll(now: 35), 14)
  }

  func testSleepAndWatchdogSchedulingGapDoNotReportAsMainThreadStall() {
    var watchdog = WatchdogHeartbeat(now: 0)
    watchdog.setSuspended(true, now: 1)
    XCTAssertNil(watchdog.poll(now: 300))
    watchdog.setSuspended(false, now: 301)
    XCTAssertNil(watchdog.poll(now: 305))
    XCTAssertNil(watchdog.poll(now: 350))
    XCTAssertNil(watchdog.poll(now: 355))
    XCTAssertNil(watchdog.poll(now: 360))
    XCTAssertEqual(watchdog.poll(now: 365), 15)
  }
}
