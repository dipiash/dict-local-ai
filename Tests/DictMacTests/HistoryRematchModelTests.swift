import Foundation
import Synchronization
import XCTest

@testable import DictLocalAI
@testable import DictStorage

@MainActor
final class HistoryRematchModelTests: IsolatedTestCase {
  private final class Stub: HistoryRematchPlanning, @unchecked Sendable {
    var profiles = true
    var preview = 3
    var apply = 3
    var failure: Error?
    var onRun: (@Sendable () -> Void)?
    var planned: HistoryReidentification.Plan?
    var cancelledAfter: Int?
    let applies = Mutex<[Bool]>([])
    let appliedPlans = Mutex<[HistoryReidentification.Plan]>([])
    func canRematch() throws -> Bool { profiles }
    func plan(
      isCancelled: @escaping @Sendable () -> Bool, progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> HistoryReidentification.Plan {
      _ = try rematch(apply: false, recordings: nil, isCancelled: isCancelled, progress: progress)
      return planned
        ?? HistoryReidentification.Plan(
          items: (0..<preview).map {
            .init(
              recording: UUID(), slot: "S\($0)", layoutHash: "h", audioFile: "a.wav", person: nil)
          })
    }
    func apply(
      _ plan: HistoryReidentification.Plan, isCancelled: @escaping @Sendable () -> Bool,
      progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> Int {
      appliedPlans.withLock { $0.append(plan) }
      let changes = try rematch(
        apply: true, recordings: nil, isCancelled: isCancelled, progress: progress)
      if let cancelledAfter { throw HistoryReidentification.Cancelled(written: cancelledAfter) }
      return changes
    }
    func rematch(
      apply flag: Bool, recordings: Set<UUID>?, isCancelled: @escaping @Sendable () -> Bool,
      progress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> Int {
      applies.withLock { $0.append(flag) }
      onRun?()
      if let failure { throw failure }
      progress(1, 2)
      if isCancelled() { throw CancellationError() }
      return flag ? apply : preview
    }
  }

  private func model(_ stub: Stub, recording: Bool = false) async -> HistoryRematchModel {
    let model = HistoryRematchModel(service: stub, isRecording: { recording })
    await model.refreshAvailability()
    return model
  }

  func testTheTrialPassWritesNothingAndShowsTheCount() async {
    let stub = Stub()
    let model = await model(stub)
    await model.preview()
    XCTAssertEqual(model.phase, .confirming(changes: 3))
    XCTAssertEqual(stub.applies.withLock { $0 }, [false])
  }

  func testTheWriteHappensOnlyAfterTheConfirmation() async {
    let stub = Stub()
    let model = await model(stub)
    await model.confirm()
    XCTAssertEqual(model.phase, .idle, "No trial pass, no write")
    XCTAssertEqual(stub.applies.withLock { $0 }, [])
    await model.preview()
    await model.confirm()
    XCTAssertEqual(model.phase, .done(changes: 3))
    XCTAssertEqual(stub.applies.withLock { $0 }, [false, true])
  }

  func testDecliningTheCountWritesNothing() async {
    let stub = Stub()
    let model = await model(stub)
    await model.preview()
    model.dismiss()
    XCTAssertEqual(model.phase, .idle)
    XCTAssertEqual(stub.applies.withLock { $0 }, [false])
  }

  func testTheButtonIsOffWithoutProfilesAndWhileRecording() async {
    let stub = Stub()
    stub.profiles = false
    let none = await model(stub)
    XCTAssertFalse(none.canStart(recording: false))
    await none.preview()
    XCTAssertEqual(stub.applies.withLock { $0 }, [])

    let ready = await model(Stub())
    XCTAssertTrue(ready.canStart(recording: false))
    XCTAssertFalse(ready.canStart(recording: true))
    let recordingStub = Stub()
    let blocked = await model(recordingStub, recording: true)
    await blocked.preview()
    XCTAssertEqual(blocked.phase, .idle)
    XCTAssertEqual(recordingStub.applies.withLock { $0 }, [])
  }

  func testCancelEndsTheRunAndIsReported() async {
    let stub = Stub()
    let model = await model(stub)
    stub.onRun = { [weak model] in
      DispatchQueue.main.async { model?.cancel() }
      Thread.sleep(forTimeInterval: 0.3)
    }
    await model.preview()
    XCTAssertEqual(model.phase, .cancelled(written: 0))
    XCTAssertFalse(model.isRunning)
  }

  func testAFailureShowsALocalizedMessageNotTheErrorText() async {
    let stub = Stub()
    stub.failure = HistoryReidentification.Failure.deletionUnfinished
    let model = await model(stub)
    await model.preview()
    XCTAssertEqual(model.phase, .failed(L10n.text("people.error-purge-pending")))
  }

  func testTheSaveAppliesTheVeryPlanOfTheTrialPass() async {
    let stub = Stub()
    stub.preview = 2
    let model = await model(stub)
    await model.preview()
    await model.confirm()
    let applied = stub.appliedPlans.withLock { $0 }
    XCTAssertEqual(applied.count, 1)
    XCTAssertEqual(applied.first?.changes, 2)
    XCTAssertEqual(applied.first?.items.map(\.slot), ["S0", "S1"])
  }

  func testWhenTheDataChangedTheUserIsToldToCheckAgainAndTheOldPlanIsGone() async {
    let stub = Stub()
    let model = await model(stub)
    await model.preview()
    stub.failure = HistoryReidentification.Failure.inputChanged
    await model.confirm()
    XCTAssertEqual(model.phase, .failed(L10n.text("people.rematch-changed")))
    stub.failure = nil
    await model.confirm()
    XCTAssertEqual(stub.appliedPlans.withLock { $0.count }, 1, "No second save without a new check")
  }

  func testACancelDuringTheSaveShowsHowManySpeakersWereAlreadySaved() async {
    let stub = Stub()
    let model = await model(stub)
    await model.preview()
    stub.cancelledAfter = 2
    await model.confirm()
    XCTAssertEqual(model.phase, .cancelled(written: 2))
  }

  func testASaveThatWroteSomethingTellsOpenCardsToReadTheirLinksAgain() async {
    let stub = Stub()
    let model = await model(stub)
    let posted = expectation(forNotification: .speakerSuggestionsDidChange, object: nil)
    await model.preview()
    await model.confirm()
    await fulfillment(of: [posted], timeout: 5)
  }

  func testASaveThatWroteSomethingAlsoTellsOpenCardsToReadTheRecordAgain() async {
    let stub = Stub()
    let model = await model(stub)
    let posted = expectation(forNotification: .recordingStoreDidChange, object: nil)
    await model.preview()
    await model.confirm()
    await fulfillment(of: [posted], timeout: 5)
  }

  func testACancelAfterAWriteAlsoTellsOpenCardsToReadTheRecordAgain() async {
    let stub = Stub()
    let model = await model(stub)
    let posted = expectation(forNotification: .recordingStoreDidChange, object: nil)
    await model.preview()
    stub.cancelledAfter = 2
    await model.confirm()
    await fulfillment(of: [posted], timeout: 5)
  }

  func testTheSaveFollowsTheSameConditionAsTheStart() async {
    let stub = Stub()
    let model = await model(stub)
    await model.preview()
    XCTAssertTrue(model.canConfirm(recording: false))
    XCTAssertFalse(model.canConfirm(recording: true))
    stub.profiles = false
    await model.refreshAvailability()
    XCTAssertFalse(model.canConfirm(recording: false), "Without profiles the save is off too")
  }

  func testTheSaveIsNotRunWhileRecording() async {
    let stub = Stub()
    var recording = false
    let model = HistoryRematchModel(service: stub, isRecording: { recording })
    await model.refreshAvailability()
    await model.preview()
    recording = true
    await model.confirm()
    XCTAssertEqual(stub.appliedPlans.withLock { $0.count }, 0)
  }
}
