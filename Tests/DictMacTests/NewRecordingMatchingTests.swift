import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI

final class NewRecordingMatchingTests: IsolatedTestCase {
  private struct Leaky: Error, CustomStringConvertible {
    var description: String { "MARKER-PROFILE-NAME" }
  }

  private final class Stub: HistoryRematching, @unchecked Sendable {
    var profiles = true
    var failure: Error?
    var changes = 1
    var onRematch: (@Sendable () -> Void)?
    let calls = Mutex<[(apply: Bool, recordings: Set<UUID>?)]>([])
    func canRematch() throws -> Bool { profiles }
    func rematch(
      apply: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
      progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> Int {
      calls.withLock { $0.append((apply, recordings)) }
      onRematch?()
      if let failure { throw failure }
      return changes
    }
  }

  private func schedule(
    _ stub: Stub, settle: @escaping @Sendable () -> Void = {}
  ) -> (events: [String], changed: Int) {
    let events = Mutex<[String]>([])
    let changed = Mutex(0)
    let matching = NewRecordingMatching(
      service: stub, settle: settle,
      event: { name, values in events.withLock { $0.append("\(name) \(values)") } },
      changed: { changed.withLock { $0 += 1 } })
    let finished = expectation(description: "done")
    matching.schedule(UUID(), done: { finished.fulfill() })
    wait(for: [finished], timeout: 5)
    return (events.withLock { $0 }, changed.withLock { $0 })
  }

  func testTheNewRecordIsMatchedAloneAndAnApplyIsRequested() {
    let stub = Stub()
    let result = schedule(stub)
    XCTAssertEqual(stub.calls.withLock { $0.count }, 1)
    XCTAssertEqual(stub.calls.withLock { $0[0].apply }, true)
    XCTAssertEqual(stub.calls.withLock { $0[0].recordings?.count }, 1)
    XCTAssertEqual(result.events, ["new_record_matched changes=1"])
    XCTAssertEqual(result.changed, 1)
  }

  private final class OwnerStub: OwnerVoiceClaiming, @unchecked Sendable {
    let calls = Mutex(0)
    var claimed = true
    func claimOwner(in recording: UUID) throws -> Bool {
      calls.withLock { $0 += 1 }
      return claimed
    }
  }

  func testOnlyADictationGoesThroughTheOwnerStepAndTheRefreshFollowsIt() {
    let owner = OwnerStub()
    let stub = Stub()
    stub.changes = 0
    let matching = NewRecordingMatching(service: stub, owner: owner, changed: {})
    for dictation in [false, true] {
      let finished = expectation(description: "done \(dictation)")
      matching.schedule(UUID(), dictation: dictation, done: { finished.fulfill() })
      wait(for: [finished], timeout: 5)
    }
    XCTAssertEqual(owner.calls.withLock { $0 }, 1)
    XCTAssertEqual(stub.calls.withLock { $0.count }, 2)
    let refreshed = Mutex(0)
    let again = NewRecordingMatching(
      service: stub, owner: owner, changed: { refreshed.withLock { $0 += 1 } })
    let finished = expectation(description: "claimed")
    again.schedule(UUID(), dictation: true, done: { finished.fulfill() })
    wait(for: [finished], timeout: 5)
    XCTAssertEqual(
      refreshed.withLock { $0 }, 1, "a claimed slot refreshes History even with no suggestion")
  }

  func testScheduleReturnsWhileTheMatchStillRuns() {
    let release = DispatchSemaphore(value: 0)
    let entered = expectation(description: "the match runs")
    let stub = Stub()
    stub.onRematch = {
      entered.fulfill()
      release.wait()
    }
    let ended = Mutex(false)
    let matching = NewRecordingMatching(service: stub)
    let finished = expectation(description: "done")
    matching.schedule(
      UUID(), dictation: true,
      done: {
        ended.withLock { $0 = true }
        finished.fulfill()
      })
    wait(for: [entered], timeout: 5)
    XCTAssertFalse(ended.withLock { $0 }, "schedule returned while the match was still blocked")
    release.signal()
    wait(for: [finished], timeout: 5)
  }

  func testAClaimedSlotRefreshesHistoryWhenTheGeneralMatchFails() {
    let owner = OwnerStub()
    let stub = Stub()
    stub.failure = Leaky()
    let refreshed = Mutex(0)
    let matching = NewRecordingMatching(
      service: stub, owner: owner, changed: { refreshed.withLock { $0 += 1 } })
    let finished = expectation(description: "done")
    matching.schedule(UUID(), dictation: true, done: { finished.fulfill() })
    wait(for: [finished], timeout: 5)
    XCTAssertEqual(refreshed.withLock { $0 }, 1)
  }

  func testAFailedOwnerStepStillRunsTheMatchOfTheOtherProfiles() {
    struct Failing: OwnerVoiceClaiming {
      func claimOwner(in recording: UUID) throws -> Bool { throw Leaky() }
    }
    let stub = Stub()
    let matching = NewRecordingMatching(service: stub, owner: Failing())
    let finished = expectation(description: "done")
    matching.schedule(UUID(), dictation: true, done: { finished.fulfill() })
    wait(for: [finished], timeout: 5)
    XCTAssertEqual(stub.calls.withLock { $0.count }, 1)
  }

  func testWithoutProfilesNothingIsCalculated() {
    let stub = Stub()
    stub.profiles = false
    let result = schedule(stub)
    XCTAssertEqual(stub.calls.withLock { $0.count }, 0)
    XCTAssertEqual(result.events, ["new_record_skipped reason=no_profiles"])
  }

  func testNothingChangedMeansNoRefresh() {
    let stub = Stub()
    stub.changes = 0
    XCTAssertEqual(schedule(stub).changed, 0)
  }

  func testQueuedSavesAreSettledBeforeTheRun() {
    let stub = Stub()
    let settledBeforeRun = Mutex(false)
    let settled = Mutex(false)
    stub.onRematch = { settledBeforeRun.withLock { $0 = settled.withLock { $0 } } }
    _ = schedule(stub, settle: { settled.withLock { $0 = true } })
    XCTAssertTrue(settledBeforeRun.withLock { $0 })
  }

  func testAFailureLogsOnlyTheTypeAndNeverThrows() {
    let stub = Stub()
    stub.failure = Leaky()
    let result = schedule(stub)
    XCTAssertEqual(result.events, ["new_record_failed error_type=Leaky"])
    XCTAssertFalse(result.events.joined().contains("MARKER"))
  }

  func testEveryEventHasOnlyKnownKeysAndNumbers() {
    let pattern =
      #"^new_record_(matched changes=\d+|owner claimed=[01]|owner_failed error_type=\w+|skipped reason=[a-z_]+|failed error_type=\w+)$"#
    for configure in [{ (_: Stub) in }, { $0.profiles = false }, { $0.failure = Leaky() }] {
      let stub = Stub()
      configure(stub)
      for event in schedule(stub).events {
        XCTAssertNotNil(event.range(of: pattern, options: .regularExpression), event)
      }
    }
  }
}
