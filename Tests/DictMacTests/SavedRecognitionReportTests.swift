import DictApplication
import DictCore
import DictStorage
import Foundation
import XCTest

@testable import DictLocalAI

final class SavedRecognitionReportTests: IsolatedTestCase {
  private let audit = DiarizationAudit(
    source: "test", duration: 4, method: "nemotron3-fast32",
    words: [
      .init(
        text: "hello", start: 0.1, end: 0.5, rawSpeaker: "system:s1", assignedSpeaker: "1",
        supportSeconds: 0.4, confidence: 0.9, reason: "matched"),
      .init(
        text: "world", start: 1.6, end: 2, rawSpeaker: nil, assignedSpeaker: nil,
        supportSeconds: 0, confidence: 0, reason: "no_turn"),
    ],
    rawTurns: [SpeakerTurn(id: "1", start: 0, end: 1.5), SpeakerTurn(id: "2", start: 1.5, end: 3)])
  private let segments = [
    TranscriptSegment(start: 0, end: 1, text: "hello", speakerID: "1", channel: "system"),
    TranscriptSegment(start: 1.6, end: 2, text: "world", speakerID: nil, channel: "system"),
  ]

  private func record() -> SavedRecognition {
    SavedRecognition(
      segments: segments, audit: audit,
      models: ["asr": .init(name: "asr", repository: "repo", revision: "rev", preset: nil)],
      hardware: .init(model: "Mac", macos: "26", ramBytes: 8), codeSha: "abc", codeDirty: false)
  }

  @MainActor
  func testSavedReportIsTheReportTheCLIWritesForTheSameResult() throws {
    let saved = record()
    var cli = RecognitionReport(mode: "meeting", input: .init(path: "x", duration: 4))
    cli.models = saved.models
    cli.hardware = saved.hardware
    cli.codeSha = saved.codeSha
    cli.codeDirty = saved.codeDirty
    cli.markUnmeasuredTimings()
    RecognitionCommandRunner.fill(&cli, segments: segments, audit: audit)

    var transcript = FileTranscript(source: "Meeting", duration: 4)
    transcript.segments = segments
    transcript.recognition = saved
    var fromHistory = try XCTUnwrap(RecognitionReport.saved(transcript, id: UUID()))
    fromHistory.runId = cli.runId
    fromHistory.input = cli.input
    XCTAssertEqual(try fromHistory.data(), try cli.data())

    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: fromHistory.data()) as? [String: Any])
    for key in ["segments", "words", "diarizer_turns", "timings", "models", "code_sha"] {
      XCTAssertNotNil(object[key], key)
    }
    XCTAssertEqual((object["words"] as? [[String: Any]])?.count, 2)
  }

  @MainActor
  func testSavedFileReportIsTheReportTheCLIWritesInFileMode() throws {
    var saved = record()
    saved.mode = "file"
    var cli = RecognitionReport(mode: "file", input: .init(path: "x", duration: 4))
    cli.models = saved.models
    cli.hardware = saved.hardware
    cli.codeSha = saved.codeSha
    cli.codeDirty = saved.codeDirty
    cli.markUnmeasuredTimings(mode: .file)
    RecognitionCommandRunner.fill(&cli, segments: segments, audit: audit)

    var transcript = FileTranscript(source: "a.wav", duration: 4)
    transcript.segments = segments
    transcript.recognition = saved
    var fromHistory = try XCTUnwrap(RecognitionReport.saved(transcript, id: UUID()))
    fromHistory.runId = cli.runId
    fromHistory.input = cli.input
    XCTAssertEqual(try fromHistory.data(), try cli.data())
    XCTAssertEqual(Set(fromHistory.timings.keys), Set(RecognitionReport.fileTimingKeys))
    XCTAssertEqual(fromHistory.mode, "file")
    XCTAssertEqual(fromHistory.words.count, 2)
    XCTAssertEqual(fromHistory.diarizerTurns?.count, 2)
  }

  func testTheSavedReportKeepsTheWarningThatSaysWhyAFileHasNoSpeakers() throws {
    var saved = record()
    saved.mode = "file"
    saved.warnings = ["no speakers"]
    var transcript = FileTranscript(source: "a.wav", duration: 4)
    transcript.recognition = saved
    XCTAssertEqual(
      try XCTUnwrap(RecognitionReport.saved(transcript, id: UUID())).warnings, ["no speakers"])
    transcript.recognition = record()
    XCTAssertEqual(try XCTUnwrap(RecognitionReport.saved(transcript, id: UUID())).warnings, [])
  }

  func testSavedReportHasEveryTimingFieldOfAMeetingReportAndMarksThemUnmeasured() throws {
    var transcript = FileTranscript(source: "Meeting", duration: 4)
    transcript.recognition = record()
    let report = try XCTUnwrap(RecognitionReport.saved(transcript, id: UUID()))
    XCTAssertEqual(Set(report.timings.keys), Set(RecognitionReport.meetingTimingKeys))
    XCTAssertTrue(report.timings.values.allSatisfy { $0 == .notInstrumented })
    XCTAssertTrue(RecognitionReport.meetingTimingKeys.contains("feed_and_decode"))
    XCTAssertTrue(RecognitionReport.meetingTimingKeys.contains("finish_and_final_alignment"))
  }

  @MainActor
  func testEditedTranscriptDoesNotChangeTheExportedReport() throws {
    var transcript = FileTranscript(source: "Meeting", duration: 4)
    transcript.segments = segments
    transcript.recognition = record()
    let id = UUID()
    let before = try XCTUnwrap(RecognitionReport.saved(transcript, id: id))
    transcript.segments[0] = TranscriptSegment(
      start: 0, end: 1, text: "edited by the user", speakerID: "1", channel: "system")
    var after = try XCTUnwrap(RecognitionReport.saved(transcript, id: id))
    after.runId = before.runId
    XCTAssertEqual(try after.data(), try before.data())
  }

  func testRecordWithoutSavedRecognitionHasNoReport() {
    XCTAssertNil(RecognitionReport.saved(FileTranscript(source: "Old", duration: 1), id: UUID()))
  }

  func testJournalKeepsTheRecognitionThroughFinalizationAndLaterEdits() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let journal = MeetingJournal(directory: folder)
    let id = journal.begin(FileTranscript(source: "Meeting", duration: 0))
    journal.append(segments, until: 2)
    journal.replaceSegments(segments, recognition: record())
    journal.finish(duration: 4, complete: true)
    var restored = try XCTUnwrap(journal.read(id))
    XCTAssertEqual(restored.recognition, record())
    restored.segments[0] = TranscriptSegment(
      start: 0, end: 1, text: "edited", speakerID: "1", channel: "system")
    try journal.save(restored, to: id)
    XCTAssertEqual(try XCTUnwrap(journal.read(id)).recognition, record())
  }

  @MainActor
  func testExportWritesTheSavedReportWithoutRecognizingAndRejectsAnOldRecord() throws {
    let store = try RecordingDatabase.require()
    var meeting = FileTranscript(source: "Meeting", duration: 4)
    meeting.segments = segments
    meeting.recognition = record()
    let withReport = UUID()
    let old = UUID()
    _ = try store.create(meeting, category: .meeting, id: withReport, date: Date())
    _ = try store.create(
      FileTranscript(source: "Old", duration: 1), category: .meeting, id: old, date: Date())
    defer {
      try? store.delete(withReport)
      try? store.delete(old)
    }
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: output) }
    XCTAssertEqual(
      RecognitionCommandRunner.exportSaved(id: withReport.uuidString, to: output.path),
      RecognitionExitStatus.success)
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any])
    XCTAssertEqual(object["code_sha"] as? String, "abc")
    XCTAssertEqual((object["diarizer_turns"] as? [Any])?.count, 2)
    XCTAssertEqual(
      RecognitionCommandRunner.exportSaved(id: old.uuidString, to: output.path),
      RecognitionExitStatus.processing)
    XCTAssertEqual(
      RecognitionCommandRunner.exportSaved(id: "nope", to: output.path),
      RecognitionExitStatus.arguments)
  }

  func testExportCommandIsParsed() {
    XCTAssertEqual(
      RecognitionArguments.parse([
        "--export-recognition-report", "id", "--report-json", "out.json",
      ]), .export(recordingID: "id", output: "out.json"))
    guard case .invalid? = RecognitionArguments.parse(["--export-recognition-report", "id"]) else {
      return XCTFail("A missing output must be rejected")
    }
  }
}
