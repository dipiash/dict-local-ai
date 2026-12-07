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
    phase = .choosing
  }

  func choose(_ urls: [URL]) {
    guard phase == .choosing else { return }
    files = urls
  }

  func importFiles(consented: Bool) async {
    guard phase == .choosing, consented, !files.isEmpty, let person else { return }
    phase = .checking
    let files = files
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
              source: { try reader.source(at: url) }, analyzer: analyzer, saver: saver,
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
