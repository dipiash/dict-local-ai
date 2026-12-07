import DictApplication
import DictCore
import Foundation

struct FileQueueItem: Identifiable {
  enum Status: Equatable { case waiting, running, done, failed, cancelled }

  let id = UUID()
  let url: URL
  var identifySpeakers: Bool
  var compareChunks: Bool
  var status = Status.waiting
  var transcript: FileTranscript?
  var audit: DiarizationAudit?
  var reviewCandidates: [DiarizationAudit.PipelineObservation] = []
  var splitCandidates: [DiarizationSplitReview.Candidate] = []
  var unsaved = false
  var diverged = true
  var recordID: UUID?
  var detail: String?

  var name: String { url.lastPathComponent }
  var isActive: Bool { status == .waiting || status == .running }
  var evictable: Bool { recordID != nil && !diverged && !isActive }

  mutating func reset() {
    status = .waiting
    transcript = nil
    audit = nil
    reviewCandidates = []
    splitCandidates = []
    unsaved = false
    diverged = true
    recordID = nil
    detail = nil
  }
}
