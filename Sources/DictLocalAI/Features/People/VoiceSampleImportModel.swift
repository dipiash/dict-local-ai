import Combine
import DictCore
import DictStorage
import Foundation

@MainActor
final class VoiceSampleImportModel: ObservableObject {
  struct FileResult: Equatable, Identifiable {
    enum Outcome: Equatable {
      case saved
      case refused(String)
    }
    let id = UUID()
    let name: String
    let outcome: Outcome
    var note: String?
    var refusal: VoiceEnrollmentGate.Refusal?
  }

  enum Phase: Equatable {
    case idle, choosing, checking
    case done([FileResult])
    case failed(String)
  }

  struct RangeDraft: Equatable, Sendable {
    var start = ""
    var end = ""

    func selection() throws -> VoiceSampleRange? {
      let first = start.trimmingCharacters(in: .whitespacesAndNewlines)
      let last = end.trimmingCharacters(in: .whitespacesAndNewlines)
      if first.isEmpty && last.isEmpty { return nil }
      guard let a = Double(first.replacingOccurrences(of: ",", with: ".")),
        let b = Double(last.replacingOccurrences(of: ",", with: "."))
      else { throw VoiceSampleRange.Failure.invalidBounds }
      return try VoiceSampleRange(start: a, end: b)
    }

    var isValid: Bool {
      do {
        _ = try selection()
        return true
      } catch { return false }
    }
  }

  @Published private(set) var ranges: [URL: RangeDraft] = [:]
  @Published private(set) var phase = Phase.idle
  @Published private(set) var files: [URL] = []
  @Published private(set) var needsModels = false
  private(set) var person: (id: UUID, name: String, isSelf: Bool)?

  private let saver: any VoiceSampleSaving
  private let reader: any VoiceSampleFileReading
  private let makeAnalyzer: @Sendable () throws -> any VoiceSampleAnalyzing
  private let onSaved: () async -> Void

  init(
    saver: any VoiceSampleSaving, reader: any VoiceSampleFileReading = AudioFileSampleReader(),
    makeAnalyzer: @escaping @Sendable () throws -> any VoiceSampleAnalyzing,
    onSaved: @escaping () async -> Void
  ) {
    self.saver = saver
    self.reader = reader
    self.makeAnalyzer = makeAnalyzer
    self.onSaved = onSaved
  }

  func begin(person id: UUID, name: String, isSelf: Bool) {
    person = (id, name, isSelf)
    files = []
    ranges = [:]
    phase = .choosing
  }

  func choose(_ urls: [URL]) {
    guard phase == .choosing else { return }
    files = urls
    ranges = [:]
  }

  var canImport: Bool {
    phase == .choosing && !files.isEmpty && files.allSatisfy { range(for: $0).isValid }
  }

  func range(for url: URL) -> RangeDraft { ranges[url] ?? RangeDraft() }

  func setRange(_ draft: RangeDraft, for url: URL) {
    guard phase == .choosing, files.contains(url) else { return }
    ranges[url] = draft
  }

  func importFiles(consented: Bool) async {
    guard canImport, consented, let person else { return }
    phase = .checking
    let files = files
    let ranges = ranges
    let reader = reader
    let saver = saver
    let makeAnalyzer = makeAnalyzer
    let locale = Locale.current.identifier
    typealias Raw = VoiceSampleEnrollment.Raw
    do {
      let raws: [(String, Raw)] = try await Task.detached {
        let analyzer = try makeAnalyzer()
        return files.map { url in
          (
            url.lastPathComponent,
            VoiceSampleEnrollment.run(
              source: {
                let source = try reader.source(at: url)
                if let range = try ranges[url]?.selection() {
                  return try range.select(from: source)
                }
                return source
              }, analyzer: analyzer, saver: saver,
              person: person.id, isSelf: person.isSelf, locale: locale, kind: .fileRange)
          )
        }
      }.value
      let results = raws.map { name, raw -> FileResult in
        switch raw {
        case .saved(let trimmed):
          return FileResult(
            name: name, outcome: .saved,
            note: trimmed ? L10n.text("people.import-first-60-seconds") : nil)
        case .refused(let code):
          return FileResult(
            name: name, outcome: .refused(Self.message(for: code)), refusal: code)
        case .failed(let error):
          return FileResult(name: name, outcome: .refused(Self.message(forFile: error)))
        }
      }
      self.files = []
      self.ranges = [:]
      phase = .done(results)
      if results.contains(where: { $0.outcome == .saved }) { await onSaved() }
    } catch {
      needsModels = (error as? VoiceSampleError) == .modelsMissing
      phase = .failed(Self.message(forFile: error))
    }
  }

  func close() {
    phase = .idle
    needsModels = false
    person = nil
    files = []
    ranges = [:]
  }

  static func message(for refusal: VoiceEnrollmentGate.Refusal) -> String {
    switch refusal {
    case .speechBelowHardFloor, .speechBelowMinimum: L10n.text("people.refusal-too-short")
    case .severalVoices: L10n.text("people.refusal-several-voices")
    case .clipping: L10n.text("people.refusal-too-loud")
    case .tooQuiet: L10n.text("people.refusal-too-quiet")
    default: L10n.text("people.refusal-generic")
    }
  }

  static func message(forFile error: Error) -> String {
    if error is VoiceSampleRange.Failure { return L10n.text("people.range-invalid") }
    switch error as? VoiceSampleError {
    case .modelsMissing: return L10n.text("people.error-enroll-models")
    case nil:
      if error is PeopleStoreError || error is VoiceDataError {
        return PeopleModel.message(for: error)
      }
      return L10n.text("people.refusal-file-unreadable")
    }
  }
}
