import XCTest

@testable import DictLocalAI

final class QuitCompletionWaiterTests: IsolatedTestCase {
  func testAnswersOnceWhenTheWorkEndsInTime() {
    let answered = expectation(description: "answered")
    nonisolated(unsafe) var results: [Bool] = []
    QuitCompletionWaiter.run(
      limit: 5, work: { Thread.sleep(forTimeInterval: 0.05) },
      completion: { timedOut in
        results.append(timedOut)
        answered.fulfill()
      })
    wait(for: [answered], timeout: 3)
    XCTAssertEqual(results, [false])
  }

  func testAnswersAtTheLimitWhenTheWorkIsStuckAndNeverTwice() {
    let answered = expectation(description: "answered")
    let began = Date()
    nonisolated(unsafe) var results: [Bool] = []
    QuitCompletionWaiter.run(
      limit: 0.3, work: { Thread.sleep(forTimeInterval: 1.5) },
      completion: { timedOut in
        results.append(timedOut)
        answered.fulfill()
      })
    wait(for: [answered], timeout: 1.2)
    XCTAssertLessThan(Date().timeIntervalSince(began), 1.2)
    let late = expectation(description: "late")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { late.fulfill() }
    wait(for: [late], timeout: 3)
    XCTAssertEqual(results, [true])
  }

  func testBlockingWaitReturnsAtTheLimitForStuckWork() {
    let began = Date()
    XCTAssertFalse(
      QuitCompletionWaiter.waitForCompletion(
        limit: 0.3, work: { Thread.sleep(forTimeInterval: 1.5) }))
    XCTAssertLessThan(Date().timeIntervalSince(began), 1)
    XCTAssertTrue(QuitCompletionWaiter.waitForCompletion(limit: 5, work: {}))
  }
}
