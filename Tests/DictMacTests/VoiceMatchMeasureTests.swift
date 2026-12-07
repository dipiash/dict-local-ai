import Foundation
import XCTest

@testable import DictCore
@testable import DictLocalAI

final class VoiceMatchMeasureTests: IsolatedTestCase {
  private struct Plan: Decodable {
    let clip: String
    let clipOffset: Double
    let referenceTrain: String
    let models: String
    let output: String
    let parts: [String]
    let report: String?
  }

  private struct Piece: Decodable {
    let who: String
    let start: Double
    let end: Double
  }

  private struct Reference: Decodable {
    let labels: [Piece]
  }

  private struct Fold: Encodable {
    let who: String
    let seconds: Double
    let vector: [Float]?
    let profiles: [String: [Float]]
    let ungated: [String: [Float]]
  }

  private struct ReplyVector: Encodable {
    let index: Int
    let speaker: String
    let start: Double
    let end: Double
    let vector: [Float]?
  }

  private func read(_ path: String) throws -> [Float] {
    let reader = try AudioFileReader(url: URL(fileURLWithPath: path))
    return PCM16.roundTrip(try reader.read(0..<reader.sampleCount, session: RecognitionSession()))
  }

  private func glue(
    _ samples: [Float], pieces: [Piece], offset: Double, silenceSeconds: Double = 0
  ) -> [Float] {
    let rate = Double(VoiceSampleAudio.sampleRate)
    var glued: [Float] = []
    for piece in pieces {
      if !glued.isEmpty { glued += [Float](repeating: 0, count: Int(silenceSeconds * rate)) }
      let first = max(0, Int(((piece.start - offset) * rate).rounded()))
      let last = min(samples.count, Int(((piece.end - offset) * rate).rounded()))
      if first < last { glued += samples[first..<last] }
    }
    return glued
  }

  private func ungatedVector(
    _ voice: SpeakerTurnVoice, samples: [Float], pieces: [Piece], offset: Double
  ) throws -> [Float]? {
    let glued = glue(samples, pieces: pieces, offset: offset)
    return try voice.vector(
      samples: glued, start: 0, end: Double(glued.count) / Double(VoiceSampleAudio.sampleRate))
  }

  private func sampleVector(
    _ analyzer: VoiceSampleAnalyzer, samples: [Float], pieces: [Piece], offset: Double
  ) throws -> (vector: [Float]?, verdict: String) {
    switch try analyzer.analyze(samples: glue(samples, pieces: pieces, offset: offset)).verdict {
    case .accepted(let accepted): return (accepted.vector, "accepted")
    case .refused(let code): return (nil, code.rawValue)
    }
  }

  private struct GateRow: Encodable {
    let person: Int
    let variant: String
    let verdict: String
    let pieces: Int
    let windows: Int
    let kept: Int
    let coverage: Double
    let droppedCosines: [Double]
    let droppedPieces: [Int]
  }

  private func gateRow(
    _ analyzer: VoiceSampleAnalyzer, person: Int, variant: String, samples: [Float],
    pieces: [Piece], silence: Double
  ) throws -> GateRow {
    let rate = Double(VoiceSampleAudio.sampleRate)
    let verdict: String
    switch try analyzer.analyze(samples: samples).verdict {
    case .accepted: verdict = "accepted"
    case .refused(let code): verdict = code.rawValue
    }
    let segments = try analyzer.vad(samples).map {
      VoiceEnrollmentGate.SpeechSegment(
        start: Double($0.lowerBound) / rate, end: Double($0.upperBound) / rate)
    }
    let starts = analyzer.gate.windowStarts(sampleCount: samples.count, segments: segments)
    let windows = starts.map {
      SpeakerTurnRefiner.Window(
        slot: "sample", start: Double($0) / rate,
        end: Double($0 + analyzer.gate.windowSamples) / rate)
    }
    let vectors = try analyzer.embedder.embeddings(samples: samples, windows: windows)
    let units = vectors.map { v -> [Double] in
      let d = v.map(Double.init)
      let norm = d.reduce(0) { $0 + $1 * $1 }.squareRoot()
      return d.map { $0 / norm }
    }
    func dot(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
    var medoid = 0
    var best = -Double.infinity
    for i in units.indices {
      let total = units.reduce(0) { $0 + dot(units[i], $1) }
      if total > best {
        best = total
        medoid = i
      }
    }
    let minimum = analyzer.gate.settings.medoidMinimumCosine
    let kept = units.indices.filter { dot(units[medoid], units[$0]) >= minimum }
    let dropped = units.indices.filter { !kept.contains($0) }.map { dot(units[medoid], units[$0]) }
    let geometry = VoiceSampleAudio.SpeechGeometry(
      segments: segments, windowSamples: analyzer.gate.windowSamples)
    let all = geometry.speechFrames(inWindowsAt: starts)
    let keptFrames = geometry.speechFrames(inWindowsAt: kept.map { starts[$0] })
    let share = all == 0 ? 0 : Double(keptFrames) / Double(all)
    var edges: [Double] = []
    var cursor = 0.0
    for piece in pieces {
      cursor += piece.end - piece.start
      edges.append(cursor)
      cursor += silence
    }
    let droppedPieces = units.indices.filter { !kept.contains($0) }.map { index -> Int in
      let middle = (Double(starts[index]) + Double(analyzer.gate.windowSamples) / 2) / rate
      return (edges.firstIndex { middle <= $0 + silence / 2 } ?? edges.count - 1) + 1
    }
    return GateRow(
      person: person, variant: variant, verdict: verdict, pieces: pieces.count,
      windows: units.count,
      kept: kept.count, coverage: share, droppedCosines: dropped.sorted(),
      droppedPieces: droppedPieces)
  }

  private static func line(_ row: GateRow) -> String {
    let dropped = row.droppedCosines.map { String(format: "%.2f", $0) }.joined(separator: " ")
    let coverage = String(format: "%.3f", row.coverage)
    return "gate person \(row.person) | \(row.variant) | \(row.verdict) | pieces \(row.pieces)"
      + " | windows \(row.windows) | kept \(row.kept) | coverage \(coverage)"
      + " | dropped cos: \(dropped) | dropped in pieces \(row.droppedPieces)"
  }

  func testGateLineHoldsNoPersonLabel() throws {
    let row = GateRow(
      person: 2, variant: "joined", verdict: "several_voices", pieces: 7, windows: 34, kept: 28,
      coverage: 0.892, droppedCosines: [0.27], droppedPieces: [4])
    XCTAssertTrue(Self.line(row).hasPrefix("gate person 2 | joined"))
    let json = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
    XCTAssertFalse(json.contains("who"))
  }

  func testMeasure() throws {
    guard let path = ProcessInfo.processInfo.environment["VOICE_MATCH_MEASURE"] else {
      throw XCTSkip("VOICE_MATCH_MEASURE is not set")
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let plan = try decoder.decode(Plan.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let output = URL(fileURLWithPath: plan.output, isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let analyzer = try VoiceSampleAnalyzer.live(directory: URL(fileURLWithPath: plan.models))
    let samples = try read(plan.clip)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    if plan.parts.contains("profiles") {
      let train = try decoder.decode(
        Reference.self, from: Data(contentsOf: URL(fileURLWithPath: plan.referenceTrain))
      ).labels
      let minimum = VoiceEnrollmentGate.Settings().minimumSpeechSeconds
      var people: [String: [Piece]] = [:]
      for piece in train { people[piece.who, default: []].append(piece) }
      func seconds(_ pieces: [Piece]) -> Double { pieces.reduce(0) { $0 + $1.end - $1.start } }
      let eligible = people.filter { seconds($0.value) >= minimum }.keys.sorted()
      let folder = output.appendingPathComponent("profiles", isDirectory: true)
      try? FileManager.default.removeItem(at: folder)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let voice = SpeakerTurnVoice(analyzer: analyzer)
      var fullUngated: [String: [Float]] = [:]
      var full: [String: [Float]] = [:]
      var verdicts: [String: String] = [:]
      for who in eligible {
        let made = try sampleVector(
          analyzer, samples: samples, pieces: people[who] ?? [], offset: plan.clipOffset)
        verdicts[who] = made.verdict
        fullUngated[who] = try ungatedVector(
          voice, samples: samples, pieces: people[who] ?? [], offset: plan.clipOffset)
        if let vector = made.vector {
          full[who] = vector
          try VoiceProfileFiles.write(
            .init(label: who, vectors: [vector]), modelID: VoiceProfileModel.id, to: folder)
        }
      }
      let ungatedFolder = output.appendingPathComponent("profiles-ungated", isDirectory: true)
      try? FileManager.default.removeItem(at: ungatedFolder)
      try FileManager.default.createDirectory(at: ungatedFolder, withIntermediateDirectories: true)
      for (who, vector) in fullUngated {
        try VoiceProfileFiles.write(
          .init(label: who, vectors: [vector]), modelID: VoiceProfileModel.id, to: ungatedFolder)
      }
      var folds: [Fold] = []
      for (index, piece) in train.enumerated() where piece.end - piece.start >= 1.0 {
        var profiles = full
        var ungated = fullUngated
        let others = train.enumerated().filter { $0.offset != index && $0.element.who == piece.who }
          .map(\.element)
        if eligible.contains(piece.who) {
          profiles[piece.who] = nil
          ungated[piece.who] = nil
          if seconds(others) >= minimum {
            ungated[piece.who] = try ungatedVector(
              voice, samples: samples, pieces: others, offset: plan.clipOffset)
            profiles[piece.who] =
              try sampleVector(analyzer, samples: samples, pieces: others, offset: plan.clipOffset)
              .vector
          }
        }
        let vector = try voice.vector(
          samples: samples, start: piece.start - plan.clipOffset, end: piece.end - plan.clipOffset)
        folds.append(
          Fold(
            who: piece.who, seconds: piece.end - piece.start, vector: vector,
            profiles: profiles, ungated: ungated))
      }
      try encoder.encode(folds).write(to: output.appendingPathComponent("folds.json"))
      try encoder.encode(verdicts).write(to: output.appendingPathComponent("profile-verdicts.json"))
      print("profiles: \(verdicts.count) tried, \(full.count) accepted, folds: \(folds.count)")
    }

    if plan.parts.contains("gate") {
      let train = try decoder.decode(
        Reference.self, from: Data(contentsOf: URL(fileURLWithPath: plan.referenceTrain))
      ).labels
      let minimum = VoiceEnrollmentGate.Settings().minimumSpeechSeconds
      var people: [String: [Piece]] = [:]
      for piece in train { people[piece.who, default: []].append(piece) }
      var rows: [GateRow] = []
      let eligible = people.keys.sorted().filter {
        (people[$0] ?? []).reduce(0, { $0 + $1.end - $1.start }) >= minimum
      }
      for (number, who) in eligible.enumerated() {
        let mine = people[who] ?? []
        for (variant, silence) in [("joined", 0.0), ("silence 0.5 s", 0.5), ("separate", 2.5)] {
          rows.append(
            try gateRow(
              analyzer, person: number + 1, variant: variant,
              samples: glue(
                samples, pieces: mine, offset: plan.clipOffset, silenceSeconds: silence),
              pieces: mine, silence: silence))
        }
      }
      try encoder.encode(rows).write(to: output.appendingPathComponent("gate-diagnosis.json"))
      for row in rows { print(Self.line(row)) }
    }

    if plan.parts.contains("segments"), let reportPath = plan.report {
      struct Saved: Decodable {
        struct Segment: Decodable {
          let start: Double
          let end: Double
          let speaker: String?
        }
        let segments: [Segment]
      }
      let saved = try JSONDecoder().decode(
        Saved.self, from: Data(contentsOf: URL(fileURLWithPath: reportPath)))
      let voice = SpeakerTurnVoice(analyzer: analyzer)
      let segments = saved.segments.map {
        TranscriptSegment(start: $0.start, end: $0.end, text: "", speakerID: $0.speaker)
      }
      let turns = try SpeakerProfileMatching.turns(
        segments: segments, minimumSeconds: VoiceProfileMatcher.Settings().minimumTurnSeconds
      ) { try voice.vector(samples: samples, start: $0.start, end: $0.end) }
      let replies = turns.map {
        ReplyVector(
          index: $0.id, speaker: $0.speaker, start: segments[$0.id].start,
          end: segments[$0.id].end, vector: $0.vector)
      }
      try encoder.encode(replies).write(to: output.appendingPathComponent("replies.json"))
      print("replies: \(replies.count)")
    }
  }
}
