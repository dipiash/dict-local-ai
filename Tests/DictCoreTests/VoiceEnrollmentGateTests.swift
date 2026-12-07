import XCTest

@testable import DictCore

final class VoiceEnrollmentGateTests: XCTestCase {
  private let dim = 8
  private let model = "synthetic-model"

  private func voice(_ axis: Int, jitter: Int = 0) -> [Float] {
    var v = [Float](repeating: 0.02 * Float(jitter), count: dim)
    v[axis] = 1
    return v
  }

  private func starts(_ count: Int) -> [Int] { (0..<count).map { $0 * 16_000 } }

  private func candidate(
    seconds: Double = 10, windows: [[Float]]? = nil, model: String? = nil,
    signal: VoiceEnrollmentGate.SignalStats = .init(clippedShare: 0, quietShare: 0.1)
  ) -> VoiceEnrollmentGate.Candidate {
    let vectors = windows ?? (0..<5).map { voice(0, jitter: $0) }
    return .init(
      modelID: model ?? self.model, segments: [.init(start: 0, end: seconds)],
      windowStarts: starts(vectors.count), windowVectors: vectors, signal: signal)
  }

  private func gate(
    settings: VoiceEnrollmentGate.Settings = .init(),
    onEvent: @escaping @Sendable (String, String) -> Void = { _, _ in }
  ) -> VoiceEnrollmentGate {
    VoiceEnrollmentGate(modelID: model, dimension: dim, settings: settings, onEvent: onEvent)
  }

  private func refusal(_ verdict: VoiceEnrollmentGate.Verdict) -> VoiceEnrollmentGate.Refusal? {
    if case .refused(let code) = verdict { return code }
    return nil
  }

  func testOneCleanVoiceIsAcceptedWithNormalizedMeanVector() throws {
    guard case .accepted(let sample) = gate().evaluate(candidate()) else {
      return XCTFail("A clean one-voice sample was refused")
    }
    XCTAssertEqual(sample.vector.count, dim)
    XCTAssertEqual(sample.netSpeechSeconds, 10, accuracy: 1e-9)
    let norm = sample.vector.reduce(0) { $0 + Double($1) * Double($1) }.squareRoot()
    XCTAssertEqual(norm, 1, accuracy: 1e-5)
    XCTAssertEqual(sample.modelID, model)
  }

  func testSpeechBelowHardFloorIsRefused() {
    XCTAssertEqual(refusal(gate().evaluate(candidate(seconds: 2.9))), .speechBelowHardFloor)
  }

  func testSpeechBelowMinimumButAboveFloorIsRefusedWithItsOwnCode() {
    XCTAssertEqual(refusal(gate().evaluate(candidate(seconds: 7.9))), .speechBelowMinimum)
    guard case .accepted = gate().evaluate(candidate(seconds: 8)) else {
      return XCTFail("Exactly the minimum must pass")
    }
  }

  func testOverlappingSegmentsCountOnce() {
    let segments: [VoiceEnrollmentGate.SpeechSegment] = [
      .init(start: 0, end: 5), .init(start: 2, end: 6), .init(start: 6, end: 6.5),
    ]
    XCTAssertEqual(
      try XCTUnwrap(VoiceEnrollmentGate.netSpeechSeconds(segments)), 6.5, accuracy: 1e-9)
    let sample = VoiceEnrollmentGate.Candidate(
      modelID: model, segments: segments, windowStarts: starts(5),
      windowVectors: (0..<5).map { voice(0, jitter: $0) },
      signal: .init(clippedShare: 0, quietShare: 0.1))
    XCTAssertEqual(refusal(gate().evaluate(sample)), .speechBelowMinimum)
  }

  func testTwoVoicesInOneSampleAreRefused() {
    let windows = (0..<3).map { voice(0, jitter: $0) } + (0..<3).map { voice(1, jitter: $0) }
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: windows))), .severalVoices)
  }

  func testRepliesOutsideAllWindowsAreAcceptedAndStayOutOfTheVector() throws {
    let segments: [VoiceEnrollmentGate.SpeechSegment] = [
      .init(start: 0, end: 8), .init(start: 9, end: 10.3), .init(start: 12, end: 13.3),
      .init(start: 15, end: 16.3),
    ]
    let cut = gate().windowStarts(sampleCount: 17 * 16_000, segments: segments)
    XCTAssertEqual(cut, starts(7), "Only the first voice fills a window")
    let first = (0..<7).map { voice(0, jitter: $0) }
    let sample = VoiceEnrollmentGate.Candidate(
      modelID: model, segments: segments, windowStarts: cut, windowVectors: first,
      signal: .init(clippedShare: 0, quietShare: 0.1))
    guard case .accepted(let accepted) = gate().evaluate(sample) else {
      return XCTFail("The sample was refused")
    }
    XCTAssertEqual(accepted.netSpeechSeconds, 11.9, accuracy: 1e-9)
    let clean = VoiceEnrollmentGate.Candidate(
      modelID: model, segments: [.init(start: 0, end: 8)], windowStarts: cut, windowVectors: first,
      signal: .init(clippedShare: 0, quietShare: 0.1))
    guard case .accepted(let reference) = gate().evaluate(clean) else {
      return XCTFail("The clean sample was refused")
    }
    XCTAssertEqual(accepted.vector, reference.vector)
    XCTAssertLessThanOrEqual(accepted.vector[1], reference.vector[1])
  }

  func testTwoEqualGroupsOfVoicesAreRefused() {
    let windows = (0..<4).map { voice(0, jitter: $0) } + (0..<4).map { voice(1, jitter: $0) }
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: windows))), .severalVoices)
  }

  func testOppositeVectorsCancelOutAndAreRefused() {
    let a = voice(0)
    let b = a.map { -$0 }
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: [a, b, a, b]))), .severalVoices)
  }

  func testTooFewWindowsAreRefused() {
    let windows = (0..<2).map { voice(0, jitter: $0) }
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: windows))), .tooFewWindows)
  }

  func testWrongModelIsRefused() {
    XCTAssertEqual(refusal(gate().evaluate(candidate(model: "other-model"))), .modelMismatch)
  }

  func testWrongDimensionIsRefused() {
    var windows = (0..<5).map { voice(0, jitter: $0) }
    windows[2] = [Float](repeating: 1, count: dim + 1)
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: windows))), .dimensionMismatch)
  }

  func testNonFiniteAndZeroVectorsAreRefused() {
    var nan = (0..<5).map { voice(0, jitter: $0) }
    nan[1][3] = .nan
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: nan))), .invalidVector)
    var zero = (0..<5).map { voice(0, jitter: $0) }
    zero[1] = [Float](repeating: 0, count: dim)
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: zero))), .invalidVector)
  }

  func testBrokenSegmentsAreRefused() {
    for bad in [
      VoiceEnrollmentGate.SpeechSegment(start: 3, end: 1),
      .init(start: -1, end: 9), .init(start: 0, end: .infinity), .init(start: .nan, end: 4),
    ] {
      let sample = VoiceEnrollmentGate.Candidate(
        modelID: model, segments: [bad, .init(start: 0, end: 20)], windowStarts: starts(5),
        windowVectors: (0..<5).map { voice(0, jitter: $0) },
        signal: .init(clippedShare: 0, quietShare: 0.1))
      XCTAssertEqual(refusal(gate().evaluate(sample)), .invalidInput)
    }
  }

  func testClippingAndQuietSignalAreRefused() {
    XCTAssertEqual(
      refusal(
        gate().evaluate(candidate(signal: .init(clippedShare: 0.02, quietShare: 0.1)))),
      .clipping)
    XCTAssertEqual(
      refusal(
        gate().evaluate(candidate(signal: .init(clippedShare: 0, quietShare: 0.9)))),
      .tooQuiet)
    XCTAssertEqual(
      refusal(
        gate().evaluate(candidate(signal: .init(clippedShare: .nan, quietShare: 0.1)))),
      .invalidInput)
  }

  func testThresholdsAreParametersNotConstants() {
    var settings = VoiceEnrollmentGate.Settings()
    settings.minimumSpeechSeconds = 12
    XCTAssertEqual(refusal(gate(settings: settings).evaluate(candidate())), .speechBelowMinimum)
    settings.minimumSpeechSeconds = 8
    settings.medoidMinimumCosine = 0.9999
    let loose = (0..<5).map { voice(0, jitter: $0 * 3) }
    XCTAssertEqual(
      refusal(gate(settings: settings).evaluate(candidate(windows: loose))), .severalVoices)
  }

  func testEveryRefusalCodeHasAReadableStableName() {
    let names = VoiceEnrollmentGate.Refusal.allCases.map(\.rawValue)
    XCTAssertEqual(Set(names).count, names.count)
    for name in names { XCTAssertTrue(name.allSatisfy { $0.isLowercase || $0 == "_" }, name) }
  }

  final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ name: String, _ detail: String) {
      lock.lock()
      items.append("\(name) \(detail)")
      lock.unlock()
    }
    var all: [String] {
      lock.lock()
      defer { lock.unlock() }
      return items
    }
  }

  private func renderings(_ value: Any) -> String {
    var dumped = ""
    dump(value, to: &dumped)
    return "\(value)\n" + String(reflecting: value) + "\n" + dumped
  }

  func testNoInputOrOutputVectorValueReachesEventsOrReflection() throws {
    let events = Events()
    let marked: [[Float]] = (0..<5).map { [0.4242 + Float($0) * 0.001, 0.5151, 0, 0, 0, 0, 0, 0] }
    let input = candidate(windows: marked)
    let gate = gate(onEvent: events.add)
    let accepted = gate.evaluate(input)
    let refused = gate.evaluate(candidate(seconds: 1, windows: marked))
    guard case .accepted(let sample) = accepted else { return XCTFail("Marked sample refused") }
    XCTAssertEqual(
      events.all,
      ["voice_sample_gate_accepted ", "voice_sample_gate_refused code=speech_below_hard_floor"])
    var markers = ["0.4242", "0.4252", "0.4282", "0.5151"]
    markers += sample.vector.prefix(2).map { "\($0)" }
    markers += sample.vector.prefix(2).map { String(format: "%.4f", $0) }
    let shown = [renderings(input), renderings(accepted), renderings(sample), "\(refused)"]
    let text = (events.all + shown).joined(separator: "\n")
    for marker in markers { XCTAssertFalse(text.contains(marker), "Output contains \(marker)") }
    XCTAssertGreaterThan(sample.vector[0], 0.5, "The marker check must use real stored values")
  }

  final class CountingEmbedder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int {
      lock.lock()
      defer { lock.unlock() }
      return count
    }
    func windows(_ vectors: [[Float]]) -> [[Float]] {
      lock.lock()
      count += 1
      lock.unlock()
      return vectors
    }
  }

  func testEmbedderIsNotCalledBelowTheFloorOrMinimum() {
    let embedder = CountingEmbedder()
    let good = (0..<5).map { voice(0, jitter: $0) }
    let signal = VoiceEnrollmentGate.SignalStats(clippedShare: 0, quietShare: 0)
    for seconds in [0.0, 2.9, 7.9] {
      let verdict = gate().evaluate(
        modelID: model, segments: [.init(start: 0, end: seconds)], signal: signal
      ) { (starts(good.count), embedder.windows(good)) }
      XCTAssertNotNil(refusal(verdict))
    }
    XCTAssertEqual(embedder.calls, 0)
    guard
      case .accepted = gate().evaluate(
        modelID: model, segments: [.init(start: 0, end: 9)], signal: signal,
        windows: { (starts(good.count), embedder.windows(good)) })
    else { return XCTFail("A long enough sample was refused") }
    XCTAssertEqual(embedder.calls, 1)
  }

  func testShortSpeechIsRefusedForLengthEvenWhenVectorsAreBroken() {
    var broken = (0..<5).map { voice(0, jitter: $0) }
    broken[0][0] = .nan
    XCTAssertEqual(
      refusal(gate().evaluate(candidate(seconds: 2, windows: broken))), .speechBelowHardFloor)
    XCTAssertEqual(gate().checkSpeech([.init(start: 0, end: 2)]), .speechBelowHardFloor)
    XCTAssertNil(gate().checkSpeech([.init(start: 0, end: 8)]))
  }

  func testInvalidSettingsRefuseEverything() {
    var cases: [VoiceEnrollmentGate.Settings] = []
    for edit in [
      { (s: inout VoiceEnrollmentGate.Settings) in s.medoidMinimumCosine = .nan },
      { $0.medoidMinimumCosine = 1.5 },
      { $0.minimumKeptSpeechShare = 1.5 },
      { $0.minimumKeptSpeechShare = .nan },
      { $0.windowSeconds = 0 },
      { $0.windowSeconds = .infinity },
      { $0.maximumClippedShare = -0.1 },
      { $0.maximumClippedShare = 2 },
      { $0.maximumQuietShare = .nan },
      { $0.minimumSpeechSeconds = -1 },
      { $0.hardFloorSpeechSeconds = 9 },
      { $0.hardFloorSpeechSeconds = 0 },
      { $0.minimumSpeechSeconds = 0 },
      { $0.minimumSpeechSeconds = 1e20 },
      { $0.minimumSpeechSeconds = .infinity },
      { $0.minimumWindows = 1 },
      { $0.maximumWindows = 2 },
    ] {
      var settings = VoiceEnrollmentGate.Settings()
      edit(&settings)
      cases.append(settings)
    }
    for settings in cases {
      XCTAssertEqual(refusal(gate(settings: settings).evaluate(candidate())), .invalidSettings)
      XCTAssertEqual(
        gate(settings: settings).checkSpeech([.init(start: 0, end: 20)]), .invalidSettings)
    }
  }

  func testSignalSharesOutsideZeroToOneAreInvalidInput() {
    for signal in [
      VoiceEnrollmentGate.SignalStats(clippedShare: -0.1, quietShare: 0),
      .init(clippedShare: 0, quietShare: 1.1), .init(clippedShare: 0, quietShare: .nan),
    ] {
      XCTAssertEqual(refusal(gate().evaluate(candidate(signal: signal))), .invalidInput)
    }
  }

  func testTooManyWindowsAreRefusedAndTheLimitIsInclusive() {
    let limit = VoiceEnrollmentGate.Settings().maximumWindows
    let atLimit = (0..<limit).map { voice(0, jitter: $0 % 5) }
    guard case .accepted = gate().evaluate(candidate(windows: atLimit)) else {
      return XCTFail("The limit itself must pass")
    }
    let over = atLimit + [voice(0)]
    XCTAssertEqual(refusal(gate().evaluate(candidate(windows: over))), .tooManyWindows)
  }

  func testBothFormsAgreeOnEveryInputAndNeverEmbedWhenPrecheckFails() {
    let good = (0..<5).map { voice(0, jitter: $0) }
    let okSignal = VoiceEnrollmentGate.SignalStats(clippedShare: 0, quietShare: 0)
    let badSignal = VoiceEnrollmentGate.SignalStats(clippedShare: .nan, quietShare: 0)
    let table: [(String, [VoiceEnrollmentGate.SpeechSegment], VoiceEnrollmentGate.SignalStats)] = [
      (model, [.init(start: 0, end: 2)], okSignal),
      ("other", [.init(start: 0, end: 2)], okSignal),
      ("other", [.init(start: 0, end: 20)], okSignal),
      (model, [.init(start: 0, end: 2)], badSignal),
      ("other", [.init(start: 0, end: 2)], badSignal),
      (model, [], okSignal),
      (model, [.init(start: 0, end: 1e20)], okSignal),
      (model, [.init(start: 0, end: 90_000)], okSignal),
      (model, [.init(start: 0, end: 5)], okSignal),
      (model, [.init(start: 0, end: 20)], okSignal),
    ]
    for (modelID, segments, signal) in table {
      let embedder = CountingEmbedder()
      let lazy = gate().evaluate(modelID: modelID, segments: segments, signal: signal) {
        (starts(good.count), embedder.windows(good))
      }
      let eager = gate().evaluate(
        .init(
          modelID: modelID, segments: segments, windowStarts: starts(good.count),
          windowVectors: good, signal: signal))
      XCTAssertEqual(refusal(lazy), refusal(eager), "\(modelID) \(segments)")
      if gate().precheck(modelID: modelID, segments: segments, signal: signal) != nil {
        XCTAssertEqual(embedder.calls, 0, "\(modelID) \(segments)")
      }
    }
    let embedder = CountingEmbedder()
    _ = gate().evaluate(modelID: "other", segments: [.init(start: 0, end: 2)], signal: okSignal) {
      (starts(good.count), embedder.windows(good))
    }
    XCTAssertEqual(embedder.calls, 0)
  }

  func testBadSignalIsRefusedBeforeEmbeddingByBothForms() {
    let good = (0..<5).map { voice(0, jitter: $0) }
    let cases: [(VoiceEnrollmentGate.SignalStats, VoiceEnrollmentGate.Refusal)] = [
      (.init(clippedShare: 0.5, quietShare: 0), .clipping),
      (.init(clippedShare: 0, quietShare: 0.9), .tooQuiet),
    ]
    for (signal, expected) in cases {
      let segments = [VoiceEnrollmentGate.SpeechSegment(start: 0, end: 20)]
      XCTAssertEqual(
        gate().precheck(modelID: model, segments: segments, signal: signal), expected)
      let embedder = CountingEmbedder()
      let lazy = gate().evaluate(modelID: model, segments: segments, signal: signal) {
        (starts(good.count), embedder.windows(good))
      }
      let eager = gate().evaluate(
        .init(
          modelID: model, segments: segments, windowStarts: starts(good.count),
          windowVectors: good, signal: signal))
      XCTAssertEqual(refusal(lazy), expected)
      XCTAssertEqual(refusal(eager), expected)
      XCTAssertEqual(embedder.calls, 0)
    }
  }

  func testEmptyOrZeroLengthSpeechIsNeverAccepted() {
    let good = (0..<5).map { voice(0, jitter: $0) }
    let signal = VoiceEnrollmentGate.SignalStats(clippedShare: 0, quietShare: 0)
    for segments in [[], [VoiceEnrollmentGate.SpeechSegment(start: 3, end: 3)]] {
      let verdict = gate().evaluate(
        .init(
          modelID: model, segments: segments, windowStarts: starts(good.count),
          windowVectors: good, signal: signal))
      XCTAssertEqual(refusal(verdict), .speechBelowHardFloor)
    }
    var zero = VoiceEnrollmentGate.Settings()
    zero.hardFloorSpeechSeconds = 0
    zero.minimumSpeechSeconds = 0
    let verdict = gate(settings: zero).evaluate(
      .init(
        modelID: model, segments: [], windowStarts: starts(good.count), windowVectors: good,
        signal: signal))
    XCTAssertEqual(refusal(verdict), .invalidSettings)
  }

  func testDurationsAboveADayAreInvalidInputAndDescriptionsDoNotCrash() {
    let huge = VoiceEnrollmentGate.SpeechSegment(start: 0, end: 1e20)
    let verdict = gate().evaluate(
      .init(
        modelID: model, segments: [huge], windowStarts: starts(5),
        windowVectors: (0..<5).map { voice(0, jitter: $0) },
        signal: .init(clippedShare: 0, quietShare: 0)))
    XCTAssertEqual(refusal(verdict), .invalidInput)
    XCTAssertFalse("\(verdict)".isEmpty)
    XCTAssertNil(VoiceEnrollmentGate.netSpeechSeconds([huge]))
    let day = candidate(seconds: VoiceEnrollmentGate.maximumSeconds)
    guard case .accepted(let sample) = gate().evaluate(day) else {
      return XCTFail("Exactly one day must pass")
    }
    XCTAssertFalse(sample.description.isEmpty)
  }

  private let wide = 192

  private func wideWindow(cos: Double, seed: Int) -> [Float] {
    var v = [Float](repeating: 0, count: wide)
    for i in 2..<wide { v[i] = 0.003 * Float(sin(Double(seed * 31 + i))) }
    v[0] = Float(cos)
    v[1] = Float((1 - cos * cos).squareRoot())
    return v
  }

  private func wideGate() -> VoiceEnrollmentGate {
    VoiceEnrollmentGate(modelID: model, dimension: wide)
  }

  private func wideCandidate(_ windows: [[Float]]) -> VoiceEnrollmentGate.Candidate {
    .init(
      modelID: model, segments: [.init(start: 0, end: Double(windows.count) * 2)],
      windowStarts: (0..<windows.count).map { $0 * 32_000 }, windowVectors: windows,
      signal: .init(clippedShare: 0, quietShare: 0))
  }

  func testTwoCloseVoicesAtCosineSixTenthsPassTheDefaultThreshold() {
    func axisWindow(_ along: Double, seed: Int) -> [Float] {
      var v = wideWindow(cos: 1, seed: seed)
      if along != 0 {
        v[0] = Float(0.6)
        v[1] = Float(0.8)
      }
      return v
    }
    let windows = (0..<4).map { axisWindow(0, seed: $0) } + (4..<8).map { axisWindow(1, seed: $0) }
    guard case .accepted = wideGate().evaluate(wideCandidate(windows)) else {
      return XCTFail("The behavior changed: cosine 0.6 is no longer accepted at 0.35")
    }
    var strict = VoiceEnrollmentGate.Settings()
    strict.medoidMinimumCosine = 0.7
    let verdict = VoiceEnrollmentGate(modelID: model, dimension: wide, settings: strict)
      .evaluate(wideCandidate(windows))
    XCTAssertEqual(refusal(verdict), .severalVoices)
  }

  func testAForeignWindowBelowTenPercentOfSpeechIsDropped() throws {
    let main = (0..<11).map { wideWindow(cos: 1, seed: $0) }
    let windows = main + [wideWindow(cos: 0.3, seed: 99)]
    guard case .accepted(let sample) = wideGate().evaluate(wideCandidate(windows)) else {
      return XCTFail("One foreign window in twelve was refused")
    }
    let reference = main[0]
    let dot = zip(sample.vector, reference).reduce(0) { $0 + Double($1.0) * Double($1.1) }
    let norm = reference.reduce(0) { $0 + Double($1) * Double($1) }.squareRoot()
    XCTAssertGreaterThan(dot / norm, 0.999, "The foreign window must not move the vector")
  }

  func testForeignWindowsAboveTenPercentOfSpeechAreRefused() {
    let main = (0..<10).map { wideWindow(cos: 1, seed: $0) }
    let windows = main + [wideWindow(cos: 0.3, seed: 98), wideWindow(cos: 0.3, seed: 99)]
    XCTAssertEqual(refusal(wideGate().evaluate(wideCandidate(windows))), .severalVoices)
  }

  func testWindowsWithoutSpeechCoverAreRefused() {
    let windows = (0..<5).map { voice(0, jitter: $0) }
    let sample = VoiceEnrollmentGate.Candidate(
      modelID: model, segments: [.init(start: 0, end: 10)],
      windowStarts: starts(5).map { $0 + 16_000 * 20 },
      windowVectors: windows, signal: .init(clippedShare: 0, quietShare: 0))
    XCTAssertEqual(refusal(gate().evaluate(sample)), .severalVoices)
  }

  func testStartsMustMatchVectors() {
    let windows = (0..<5).map { voice(0, jitter: $0) }
    let sample = VoiceEnrollmentGate.Candidate(
      modelID: model, segments: [.init(start: 0, end: 10)], windowStarts: starts(4),
      windowVectors: windows, signal: .init(clippedShare: 0, quietShare: 0))
    XCTAssertEqual(refusal(gate().evaluate(sample)), .invalidInput)
  }

  func testSetNeedsThreeSamplesAndTwentySeconds() {
    let policy = VoiceSampleSetPolicy()
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: []), .needsMore(samples: 3, speechSeconds: 20))
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [9, 9]), .needsMore(samples: 1, speechSeconds: 2))
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [6, 6, 6]), .needsMore(samples: 3, speechSeconds: 20))
    XCTAssertEqual(policy.readiness(sampleSpeechSeconds: [8, 8, 8]), .ready)
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [20, 0.5]), .needsMore(samples: 2, speechSeconds: 0))
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [20, 0.5, 0.5]),
      .needsMore(samples: 2, speechSeconds: 0))
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [7, 7, 7]), .needsMore(samples: 3, speechSeconds: 20))
    var gateSettings = VoiceEnrollmentGate.Settings()
    gateSettings.minimumSpeechSeconds = 5
    XCTAssertEqual(
      VoiceSampleSetPolicy(gateSettings: gateSettings).readiness(sampleSpeechSeconds: [7, 7, 7]),
      .ready)
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [20, .nan, 0]),
      .needsMore(samples: 2, speechSeconds: 0))
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [20, -5, .infinity]),
      .needsMore(samples: 2, speechSeconds: 0))
    XCTAssertEqual(
      policy.readiness(sampleSpeechSeconds: [86_401, 8, 8]),
      .needsMore(samples: 1, speechSeconds: 4))
    for edit in [
      { (p: inout VoiceSampleSetPolicy) in p.minimumSamples = 0 },
      { $0.minimumTotalSpeechSeconds = 0 },
      { $0.minimumSampleSpeechSeconds = 0 },
    ] {
      var zero = VoiceSampleSetPolicy()
      edit(&zero)
      XCTAssertEqual(zero.readiness(sampleSpeechSeconds: [30, 30, 30]), .invalidPolicy)
    }
    var broken = VoiceSampleSetPolicy()
    broken.minimumTotalSpeechSeconds = .nan
    XCTAssertEqual(broken.readiness(sampleSpeechSeconds: [30, 30, 30]), .invalidPolicy)
  }

  private struct ParityFile: Decodable {
    struct Case: Decodable {
      let name: String
      let segments: [[Double]]
      let clipped: Double
      let quiet: Double
      let t: Double
      let c: Double
      let starts: [Int]
      let vectors: [[Float]]
      let expected: String
      let expectedVector: [Double]?
    }
    struct CutCase: Decodable {
      let name: String
      let segments: [[Double]]
      let sampleCount: Int
      let windowSamples: Int
      let expected: [Int]
    }
    struct SignalCase: Decodable {
      let name: String
      let segments: [[Double]]
      let samples: [Int16]
      let clipped: Double
      let quiet: Double
    }
    let cases: [Case]
    let cuts: [CutCase]
    let signals: [SignalCase]
  }

  private func segments(_ raw: [[Double]]) -> [VoiceEnrollmentGate.SpeechSegment] {
    raw.map { .init(start: $0[0], end: $0[1]) }
  }

  private func checkParity(_ url: URL) throws -> ParityFile {
    let file = try JSONDecoder().decode(ParityFile.self, from: Data(contentsOf: url))
    for item in file.cases {
      var settings = VoiceEnrollmentGate.Settings()
      settings.medoidMinimumCosine = item.t
      settings.minimumKeptSpeechShare = item.c
      let dimension = item.vectors.first?.count ?? 8
      let parityGate = VoiceEnrollmentGate(modelID: model, dimension: dimension, settings: settings)
      let verdict = parityGate.evaluate(
        .init(
          modelID: model, segments: segments(item.segments), windowStarts: item.starts,
          windowVectors: item.vectors,
          signal: .init(clippedShare: item.clipped, quietShare: item.quiet)))
      switch verdict {
      case .accepted(let sample):
        XCTAssertEqual(item.expected, "accepted", item.name)
        let expected = item.expectedVector ?? []
        XCTAssertEqual(sample.vector.count, expected.count, item.name)
        for (a, b) in zip(sample.vector, expected) {
          XCTAssertEqual(Double(a), b, accuracy: 1e-5, item.name)
        }
      case .refused(let code): XCTAssertEqual(code.rawValue, item.expected, item.name)
      }
    }
    return file
  }

  private func checkAudioParity(_ file: ParityFile) {
    for item in file.cuts {
      XCTAssertEqual(
        VoiceSampleAudio.windowStarts(
          sampleCount: item.sampleCount, segments: segments(item.segments),
          windowSamples: item.windowSamples),
        item.expected, item.name)
    }
    for item in file.signals {
      let stats = VoiceSampleAudio.signalStats(
        samples: item.samples, segments: segments(item.segments))
      XCTAssertEqual(stats.clippedShare, item.clipped, accuracy: 1e-9, item.name)
      XCTAssertEqual(stats.quietShare, item.quiet, accuracy: 1e-9, item.name)
    }
  }

  func testPythonParityFixture() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let url = root.appendingPathComponent("scripts/tests/fixtures/voice_gate_medoid_parity.json")
    let file = try checkParity(url)
    XCTAssertGreaterThan(file.cases.count, 50)
    XCTAssertGreaterThan(file.cuts.count, 5)
    XCTAssertGreaterThan(file.signals.count, 3)
    XCTAssertGreaterThan(file.cases.filter { $0.expected == "accepted" }.count, 10)
    XCTAssertGreaterThan(file.cases.filter { $0.expected == "several_voices" }.count, 10)
    checkAudioParity(file)
  }

  func testPythonParityOnRealVectorsWhenAFileIsGiven() throws {
    guard let path = ProcessInfo.processInfo.environment["VOICE_GATE_REAL_PARITY"] else {
      throw XCTSkip("VOICE_GATE_REAL_PARITY is not set")
    }
    XCTAssertGreaterThan(try checkParity(URL(fileURLWithPath: path)).cases.count, 20)
  }
}
