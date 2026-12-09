import DictApplication
import XCTest

final class ModelRestoreQueueTests: XCTestCase {
  func testStartupPrioritizesSpeechAndKeepsDiarizationDeferred() {
    var queue = ModelRestoreQueue()
    queue.requestStartup()
    XCTAssertEqual(queue.takeNext(), .ultra)
    XCTAssertEqual(queue.takeNext(), .voice)
    XCTAssertNil(queue.takeNext())
    queue.requestSpeakerModels()
    XCTAssertEqual(queue.takeNext(), .nemotron)
    XCTAssertNil(queue.takeNext())
  }

  func testEarlyDemandAndRepeatedRequestsAreCoalesced() {
    var queue = ModelRestoreQueue()
    queue.requestSpeakerModels()
    XCTAssertNil(queue.takeNext())
    queue.requestStartup()
    queue.requestStartup()
    queue.requestSpeakerModels()
    XCTAssertEqual(queue.takeNext(), .ultra)
    XCTAssertEqual(queue.takeNext(), .voice)
    XCTAssertEqual(queue.takeNext(), .nemotron)
    queue.requestSpeakerModels()
    XCTAssertNil(queue.takeNext())
  }
}
