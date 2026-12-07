import XCTest

@testable import DictApplication

final class LivePreviewTests: XCTestCase {
  func testShortTextIsShownWhole() {
    XCTAssertEqual(LivePreviewText.tail(of: "  hello there  ", limit: 40), "hello there")
  }

  func testLongTextKeepsTheLastWordsAndStartsAtAWord() {
    let text = "one two three four five six seven eight nine ten"
    let tail = LivePreviewText.tail(of: text, limit: 20)
    XCTAssertEqual(tail, "…seven eight nine ten")
    XCTAssertTrue(text.hasSuffix(tail.dropFirst()))
  }

  func testCutOnAWordStartKeepsTheWholeWord() {
    XCTAssertEqual(LivePreviewText.tail(of: "aaa bbb ccc", limit: 7), "…bbb ccc")
  }

  func testOneVeryLongWordIsCutNotDropped() {
    XCTAssertEqual(LivePreviewText.tail(of: "abcdefghij", limit: 4), "…ghij")
  }

  func testEmptyTextStaysEmpty() {
    XCTAssertEqual(LivePreviewText.tail(of: "  \n "), "")
  }

  func testCadenceAsksOncePerSecond() {
    var cadence = LivePreviewCadence()
    XCTAssertTrue(cadence.due(at: 10))
    XCTAssertFalse(cadence.due(at: 10.4))
    XCTAssertFalse(cadence.due(at: 10.99))
    XCTAssertTrue(cadence.due(at: 11))
    XCTAssertFalse(cadence.due(at: 11.5))
  }

  func testLatencySummary() throws {
    let summary = try XCTUnwrap(LatencySummary([4, 1, 3, 2]))
    XCTAssertEqual(summary.median, 2.5)
    XCTAssertEqual(summary.minimum, 1)
    XCTAssertEqual(summary.maximum, 4)
    XCTAssertEqual(summary.mean, 2.5)
    XCTAssertEqual(summary.standardDeviation, 1.2909944, accuracy: 0.0001)
    XCTAssertEqual(try XCTUnwrap(LatencySummary([7])).standardDeviation, 0)
    XCTAssertNil(LatencySummary([]))
  }

  func testLateResultOfACancelledPassDoesNotBringTheTextBack() {
    var state = LivePreviewState()
    let first = state.request(at: 10)
    XCTAssertNotNil(first)
    XCTAssertTrue(state.deliver("one", token: first!))
    XCTAssertEqual(state.text, "one")
    let running = state.request(at: 11)!
    state.clear()
    XCTAssertEqual(state.text, "")
    let again = state.request(at: 12)!
    XCTAssertFalse(state.deliver("late", token: running))
    XCTAssertEqual(state.text, "")
    XCTAssertTrue(state.deliver("new", token: again))
    XCTAssertEqual(state.text, "new")
  }

  func testFinalWindowInvalidatesAPassThatStartedBeforeIt() {
    var state = LivePreviewState()
    let token = state.request(at: 1)!
    state.clear()
    XCTAssertFalse(state.deliver("repeats final words", token: token))
    XCTAssertEqual(state.text, "")
  }

  func testStateAsksOncePerSecond() {
    var state = LivePreviewState()
    XCTAssertNotNil(state.request(at: 5))
    XCTAssertNil(state.request(at: 5.5))
    XCTAssertNotNil(state.request(at: 6))
  }

  func testTextFromBeforeADeliveredWindowIsClearedButNewerTextStays() {
    var state = LivePreviewState()
    let old = state.request(at: 1)!
    state.deliver("words of window one", token: old, generation: 0)
    state.windowDelivered(count: 1)
    XCTAssertEqual(state.text, "")
    let next = state.request(at: 2)!
    XCTAssertTrue(state.deliver("tail after two", token: next, generation: 2))
    state.windowDelivered(count: 2)
    XCTAssertEqual(state.text, "tail after two")
    state.windowDelivered(count: 3)
    XCTAssertEqual(state.text, "")
  }

  func testLagGrowthIsTheLastThirdMinusTheFirstThird() {
    XCTAssertNil(LagTrend.growth(of: [1, 2]))
    XCTAssertEqual(try XCTUnwrap(LagTrend.growth(of: [1, 1, 2, 2, 3, 3])), 2, accuracy: 1e-9)
    XCTAssertEqual(try XCTUnwrap(LagTrend.growth(of: [0.3, 0.3, 0.3])), 0, accuracy: 1e-9)
  }

  private func comparison(
    _ without: Double = 1, _ with: Double = 1, lag: Double = 0.5, lagWith: Double = 0.5,
    spread: Double = 0
  ) -> LivePreviewDefault.Comparison {
    .init(
      medianWithout: without, medianWith: with, lagWithout: lag, lagWith: lagWith,
      lagSpread: spread)
  }

  private func verdict(
    short: LivePreviewDefault.Comparison? = nil, long: LivePreviewDefault.Comparison? = nil,
    growth: Double? = 0, identical: Bool = true, counts: Bool = true
  ) -> LivePreviewDefault.Verdict {
    LivePreviewDefault.verdict(
      short: short ?? comparison(), long: long ?? comparison(),
      growthWithout: growth.map { _ in 0 }, growthWith: growth, textsIdentical: identical,
      windowCountsMatch: counts)
  }

  func testShortRunsAreOnOnlyWithinFivePercentAndTheLagWithinTheSpread() {
    XCTAssertEqual(verdict(short: comparison(1, 1.05)), .on)
    XCTAssertEqual(verdict(short: comparison(1, 1.051)), .off)
    XCTAssertEqual(verdict(short: comparison(0, 1)), .off)
    XCTAssertEqual(verdict(short: comparison(lagWith: 0.51)), .off)
    XCTAssertEqual(verdict(short: comparison(lagWith: 0.51, spread: 0.02)), .on)
  }

  func testLongRecordingMustAlsoMeetBothLimitsNotOnlyKeepTheLagFlat() {
    XCTAssertEqual(verdict(long: comparison(1, 1.2)), .off)
    XCTAssertEqual(verdict(long: comparison(lagWith: 0.8)), .off)
    XCTAssertEqual(verdict(long: comparison(1, 1.04, lagWith: 0.45)), .on)
  }

  func testGrowthOfTheLagOnTheLongRecordingTurnsTheVerdictOff() {
    XCTAssertEqual(verdict(growth: 0.05), .on)
    XCTAssertEqual(verdict(growth: 0.06), .off)
  }

  func testAnInvalidMeasurementGivesNoRecommendation() {
    XCTAssertEqual(verdict(identical: false), .measurementInvalid)
    XCTAssertEqual(verdict(counts: false), .measurementInvalid)
  }

  func testMissingDataGivesNoRecommendation() {
    let missing = LivePreviewDefault.verdict(
      short: nil, long: comparison(), growthWithout: 0, growthWith: 0, textsIdentical: true,
      windowCountsMatch: true)
    XCTAssertEqual(missing, .insufficientData)
    XCTAssertEqual(
      LivePreviewDefault.verdict(
        short: comparison(), long: nil, growthWithout: nil, growthWith: nil, textsIdentical: true,
        windowCountsMatch: true),
      .insufficientData)
    XCTAssertEqual(verdict(growth: nil), .insufficientData)
  }

  func testResultOlderThanADeliveredWindowIsRejected() {
    var state = LivePreviewState()
    let token = state.request(at: 1)!
    state.windowDelivered(count: 1)
    XCTAssertFalse(state.deliver("old words", token: token, generation: 0))
    XCTAssertEqual(state.text, "")
    XCTAssertTrue(state.deliver("tail", token: token, generation: 1))
    XCTAssertEqual(state.text, "tail")
  }
}
