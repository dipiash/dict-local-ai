import XCTest

@testable import DictApplication

@MainActor
final class ModelInstallSchedulerTests: XCTestCase {
  @MainActor private final class Fake {
    var log: [String] = []
    var voiceReady = false
    var gates: [ManagedModel: CheckedContinuation<Void, Never>] = [:]
    var concurrent = 0
    var maximumConcurrent = 0

    func install(_ kind: ManagedModel) async -> Bool {
      concurrent += 1
      maximumConcurrent = max(maximumConcurrent, concurrent)
      defer { concurrent -= 1 }
      log.append("start \(kind.rawValue)")
      if kind == .voice {
        await withTaskCancellationHandler {
          await withCheckedContinuation { gates[kind] = $0 }
        } onCancel: {
          Task { @MainActor in self.gates.removeValue(forKey: kind)?.resume() }
        }
        if Task.isCancelled {
          log.append("cancel voice")
          return false
        }
        voiceReady = true
      }
      log.append("done \(kind.rawValue)")
      return true
    }
  }

  private func make(_ fake: Fake) -> ModelInstallScheduler {
    ModelInstallScheduler(
      install: { await fake.install($0) }, voiceReady: { fake.voiceReady }, didChange: {})
  }

  private func waitForGate(_ fake: Fake, _ kind: ManagedModel) async {
    while fake.gates[kind] == nil { await Task.yield() }
  }

  func testRecognitionModelPressedDuringAutomaticVoiceInstallGoesFirst() async {
    let fake = Fake()
    let scheduler = make(fake)
    scheduler.start(.ultra)
    await waitForGate(fake, .voice)
    XCTAssertTrue(scheduler.automaticVoice)
    XCTAssertTrue(scheduler.canStart(.nemotron))
    XCTAssertFalse(scheduler.canStart(.voice))
    scheduler.start(.nemotron)
    XCTAssertFalse(scheduler.canStart(.nemotron))
    while !fake.log.contains("start nemotron") { await Task.yield() }
    await waitForGate(fake, .voice)
    fake.gates.removeValue(forKey: .voice)?.resume()
    await scheduler.waitUntilIdle()
    XCTAssertEqual(
      fake.log,
      [
        "start ultra", "done ultra", "start voice", "cancel voice", "start nemotron",
        "done nemotron", "start voice", "done voice",
      ])
    XCTAssertEqual(fake.maximumConcurrent, 1)
    XCTAssertFalse(scheduler.running)
  }

  func testPressOnAnotherModelIsRefusedWhileAModelAskedForIsInstalling() async {
    let fake = Fake()
    fake.voiceReady = true
    let scheduler = make(fake)
    scheduler.start(.ultra)
    XCTAssertTrue(scheduler.running)
    XCTAssertFalse(scheduler.canStart(.nemotron))
    scheduler.start(.nemotron)
    await scheduler.waitUntilIdle()
    XCTAssertEqual(fake.log, ["start ultra", "done ultra"])
  }

  func testVoiceReadyMeansNoAutomaticInstall() async {
    let fake = Fake()
    fake.voiceReady = true
    let scheduler = make(fake)
    scheduler.start(.nemotron)
    await scheduler.waitUntilIdle()
    XCTAssertEqual(fake.log, ["start nemotron", "done nemotron"])
  }
}
