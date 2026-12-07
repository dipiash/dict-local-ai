import Combine
import DictApplication
import DictCore
import XCTest

@testable import DictLocalAI

@MainActor
final class HistoryPlaybackControllerTests: IsolatedTestCase {
  private final class FakePlayback: ArchivedAudioPlayback {
    var onFinish: (() -> Void)?
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 60
    var started = false
    var stopped = false
    func start() -> Bool {
      started = true
      return true
    }
    func stop() { stopped = true }
  }

  private var folder: URL!
  private var fake: FakePlayback!
  private var player: HistoryPlaybackController!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    fake = FakePlayback()
    let fake = fake!
    player = HistoryPlaybackController(directory: folder, open: { _ in fake })
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: folder)
  }

  private func makeFile(_ name: String) throws {
    try Data([1]).write(to: folder.appendingPathComponent(name))
  }

  func testOffersExclusivelyExistingFilesWithPlainNames() throws {
    try makeFile("a.m4a")
    XCTAssertNotNil(player.fileURL(audioFile: "a.m4a"))
    XCTAssertNil(player.fileURL(audioFile: "missing.m4a"))
    XCTAssertNil(player.fileURL(audioFile: nil))
    XCTAssertNil(player.fileURL(audioFile: ""))
    XCTAssertNil(player.fileURL(audioFile: "../a.m4a"))
  }

  func testToggleBeginsThenEnds() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.toggle(id: id, audioFile: "a.m4a")
    XCTAssertTrue(player.isPlaying(id))
    XCTAssertTrue(fake.started)
    try player.toggle(id: id, audioFile: "a.m4a")
    XCTAssertFalse(player.isPlaying(id))
    XCTAssertTrue(fake.stopped)
  }

  func testNaturalPlaybackCompletionClearsPlayerState() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.toggle(id: id, audioFile: "a.m4a")
    fake.onFinish?()
    XCTAssertNil(player.playingRecordID)
    XCTAssertFalse(player.isPlaying(id))
  }

  func testAbsentFileAndNilNameStartNothing() throws {
    try player.toggle(id: UUID(), audioFile: "missing.m4a")
    try player.toggle(id: UUID(), audioFile: nil)
    XCTAssertNil(player.playingRecordID)
    XCTAssertFalse(fake.started)
  }

  func testStopResetsAndStartingAnotherRecordEndsTheFirst() throws {
    try makeFile("a.m4a")
    let first = UUID()
    try player.toggle(id: first, audioFile: "a.m4a")
    player.stop()
    XCTAssertNil(player.playingRecordID)
    XCTAssertTrue(fake.stopped)

    let second = UUID()
    try player.toggle(id: second, audioFile: "a.m4a")
    XCTAssertTrue(player.isPlaying(second))
    XCTAssertFalse(player.isPlaying(first))
  }

  func testUnopenableFileThrowsAndRemainsIdle() throws {
    try makeFile("a.m4a")
    let broken = HistoryPlaybackController(
      directory: folder, open: { _ in throw CocoaError(.fileReadCorruptFile) })
    XCTAssertThrowsError(try broken.toggle(id: UUID(), audioFile: "a.m4a"))
    XCTAssertNil(broken.playingRecordID)
  }

  func testPlaybackRejectsExistingNonAudioFile() throws {
    try makeFile("a.m4a")
    let real = HistoryPlaybackController(directory: folder)
    XCTAssertThrowsError(try real.toggle(id: UUID(), audioFile: "a.m4a"))
    XCTAssertNil(real.playingRecordID)
  }

  func testPlayBeginsFromGivenTime() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.play(id: id, audioFile: "a.m4a", from: 12.5)
    XCTAssertTrue(player.isPlaying(id))
    XCTAssertEqual(fake.currentTime, 12.5)
    XCTAssertTrue(fake.started)
  }

  func testPlayInsideActiveRecordJumpsWithoutStop() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.play(id: id, audioFile: "a.m4a", from: 5)
    try player.play(id: id, audioFile: "a.m4a", from: 30)
    XCTAssertEqual(fake.currentTime, 30)
    XCTAssertFalse(fake.stopped)
    XCTAssertTrue(player.isPlaying(id))
  }

  func testStartBeyondAudioEndLeavesPlaybackIdle() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.play(id: id, audioFile: "a.m4a", from: 61)
    XCTAssertNil(player.playingRecordID)
    XCTAssertFalse(fake.started)

    try player.play(id: id, audioFile: "a.m4a", from: 10)
    try player.play(id: id, audioFile: "a.m4a", from: 90)
    XCTAssertEqual(fake.currentTime, 10)
    XCTAssertTrue(player.isPlaying(id))
  }

  func testPlayingAnotherRecordFromTimeEndsThePrevious() throws {
    try makeFile("a.m4a")
    let first = UUID()
    let second = UUID()
    try player.play(id: first, audioFile: "a.m4a", from: 3)
    try player.play(id: second, audioFile: "a.m4a", from: 8)
    XCTAssertTrue(fake.stopped)
    XCTAssertTrue(player.isPlaying(second))
    XCTAssertFalse(player.isPlaying(first))
  }

  private func logLines() throws -> [String] {
    let url = try XCTUnwrap(DiagnosticLog.shared.activeLogURL)
    return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
  }

  func testPlaybackStoresStartSeekAndEndEvents() throws {
    try makeFile("a.m4a")
    fake.duration = 91.37
    try player.play(id: UUID(), audioFile: "a.m4a", from: 12.34)
    try player.play(id: player.playingRecordID!, audioFile: "a.m4a", from: 41.26)
    player.stop(reason: .viewClosed)

    let lines = try logLines()
    XCTAssertTrue(
      lines.contains { $0.hasSuffix("[history-audio] play_started from=12.3 duration=91.4") },
      "\(lines.suffix(8))")
    XCTAssertTrue(lines.contains { $0.hasSuffix("[history-audio] play_seek from=41.3") })
    XCTAssertTrue(lines.contains { $0.hasSuffix("[history-audio] play_ended reason=view_closed") })
  }

  func testPlaybackEndLogsNaturalStopAndRecordSwitch() throws {
    try makeFile("a.m4a")
    let before = try logLines().count
    try player.toggle(id: UUID(), audioFile: "a.m4a")
    fake.onFinish?()
    try player.toggle(id: UUID(), audioFile: "a.m4a")
    try player.toggle(id: player.playingRecordID!, audioFile: "a.m4a")
    try player.toggle(id: UUID(), audioFile: "a.m4a")
    try player.toggle(id: UUID(), audioFile: "a.m4a")

    let ended = try logLines().dropFirst(before).filter { $0.contains("play_ended") }
    XCTAssertEqual(
      ended.compactMap { $0.split(separator: " ").last(where: { $0.hasPrefix("reason=") }) },
      ["reason=finished", "reason=stopped", "reason=switched"])
  }

  func testPositionTracksPlaybackExclusivelyAfterRefresh() throws {
    try makeFile("a.m4a")
    XCTAssertEqual(player.position, 0)
    XCTAssertFalse(player.isTracking)
    try player.toggle(id: UUID(), audioFile: "a.m4a")
    XCTAssertTrue(player.isTracking)
    XCTAssertEqual(player.duration, 60)
    fake.currentTime = 17.5
    player.updatePlaybackPosition()
    XCTAssertEqual(player.position, 17.5)
  }

  func testSliderSeekUpdatesActivePlaybackAndWritesDiagnostic() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.toggle(id: id, audioFile: "a.m4a")
    try player.seek(id: id, audioFile: "a.m4a", to: 33)
    XCTAssertEqual(fake.currentTime, 33)
    XCTAssertEqual(player.position, 33)
    XCTAssertFalse(fake.stopped)
    XCTAssertTrue(
      try logLines().contains { $0.hasSuffix("[history-audio] play_seek from=33.0 source=slider") })
  }

  func testSeekOnIdleRecordBeginsFromThatTime() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.seek(id: id, audioFile: "a.m4a", to: 12)
    XCTAssertTrue(player.isPlaying(id))
    XCTAssertEqual(fake.currentTime, 12)
    XCTAssertEqual(player.position, 12)
  }

  func testSeekToTheEndRemainsInsideTheRecord() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.toggle(id: id, audioFile: "a.m4a")
    try player.seek(id: id, audioFile: "a.m4a", to: 60)
    XCTAssertTrue(player.isPlaying(id))
    XCTAssertEqual(fake.currentTime, 59.9, accuracy: 0.001)
  }

  func testSeekOnIdleRecordPastTheFileEndRemainsInsideTheFile() throws {
    try makeFile("a.m4a")
    let id = UUID()
    try player.seek(id: id, audioFile: "a.m4a", to: 90)
    XCTAssertTrue(player.isPlaying(id))
    XCTAssertEqual(fake.currentTime, 59.9, accuracy: 0.001)
  }

  func testEndOfRecordResetsPositionAndEndsTimer() throws {
    try makeFile("a.m4a")
    try player.toggle(id: UUID(), audioFile: "a.m4a")
    fake.currentTime = 59
    player.updatePlaybackPosition()
    fake.onFinish?()
    XCTAssertEqual(player.position, 0)
    XCTAssertEqual(player.duration, 0)
    XCTAssertFalse(player.isTracking)
  }

  func testSelectingDifferentRecordClearsPlaybackPosition() throws {
    try makeFile("a.m4a")
    try player.play(id: UUID(), audioFile: "a.m4a", from: 40)
    XCTAssertEqual(player.position, 40)
    player.stop(reason: .switched)
    XCTAssertEqual(player.position, 0)
    XCTAssertFalse(player.isTracking)
    try player.toggle(id: UUID(), audioFile: "a.m4a")
    XCTAssertEqual(player.position, fake.currentTime)
  }

  func testHistoryListRefreshesOnPlaybackStateTransitionsOnly() async throws {
    try makeFile("a.m4a")
    let store = HistoryStore(
      history: RecordingHistory(repository: { throw CocoaError(.fileNoSuchFile) }), audio: player)
    // Let the first reload finish, so its own change is not counted.
    try await Task.sleep(for: .milliseconds(300))
    var redraws = 0
    let sub = store.objectWillChange.sink { redraws += 1 }
    defer { sub.cancel() }

    try player.toggle(id: UUID(), audioFile: "a.m4a")
    XCTAssertEqual(redraws, 1)
    fake.currentTime = 10
    player.updatePlaybackPosition()
    fake.currentTime = 11
    player.updatePlaybackPosition()
    XCTAssertEqual(redraws, 1)
    player.stop()
    XCTAssertEqual(redraws, 2)
  }

  func testPlaybackTimeFormatting() {
    XCTAssertEqual(HistoryPlaybackSlider.clock(754), "12:34")
    XCTAssertEqual(HistoryPlaybackSlider.clock(2282), "38:02")
    XCTAssertEqual(HistoryPlaybackSlider.clock(3723), "1:02:03")
    XCTAssertEqual(HistoryPlaybackSlider.clock(-5), "00:00")
  }

  func testDragCommitsOneSeekOnRelease() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true))
    XCTAssertNil(gate.valueChanged(10, shown: 0))
    XCTAssertNil(gate.valueChanged(20, shown: 10))
    XCTAssertEqual(gate.editingChanged(false), 20)
    XCTAssertNil(gate.editingChanged(false))
  }

  func testSeekGateSeeksAtOnceWhenThePositionChangesWithoutADrag() {
    var gate = SeekCommitTracker()
    XCTAssertEqual(gate.valueChanged(15, shown: 10), 15)
    XCTAssertEqual(gate.valueChanged(20, shown: 15), 20)
  }

  func testSeekGateIgnoresTheSamePositionAsShown() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.valueChanged(10, shown: 10))
  }

  func testSeekGateDoesNotSeekAgainWhenTheSamePositionArrivesAfterRelease() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true))
    XCTAssertNil(gate.valueChanged(1042.2, shown: 0))
    XCTAssertEqual(gate.editingChanged(false), 1042.2)
    // Playback has advanced beyond the earlier slider value.
    XCTAssertNil(gate.valueChanged(1042.2, shown: 1042.22))
  }

  func testSeekGateSeeksOnceWhenThePositionChangesExclusivelyAtRelease() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true))
    XCTAssertNil(gate.editingChanged(false))
    XCTAssertEqual(gate.valueChanged(30, shown: 5), 30)
    XCTAssertNil(gate.valueChanged(30, shown: 30.02))
  }

  func testNewDragCanCommitSamePositionAgain() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true, at: 0))
    XCTAssertNil(gate.valueChanged(20, shown: 0))
    XCTAssertEqual(gate.editingChanged(false, at: 1), 20)
    XCTAssertNil(gate.editingChanged(true, at: 5))
    XCTAssertNil(gate.valueChanged(20, shown: 60))
    XCTAssertEqual(gate.editingChanged(false, at: 6), 20)
  }

  // Seen in a hosted slider: after a release SwiftUI runs press, same value, release again at once.
  func testSeekCommitSuppressesRepeatedGestureImmediatelyAfterSeek() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true, at: 100.000))
    XCTAssertNil(gate.valueChanged(1.8246989011830486, shown: 0))
    XCTAssertEqual(gate.editingChanged(false, at: 100.041), 1.8246989011830486)
    XCTAssertNil(gate.editingChanged(true, at: 100.041))
    XCTAssertNil(gate.valueChanged(1.8246989011830486, shown: 1.8459989011830487))
    XCTAssertNil(gate.editingChanged(false, at: 100.041))
  }

  func testSeekCommitSuppressesReplayAfterTwoHundredMilliseconds() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true, at: 10.0))
    XCTAssertNil(gate.valueChanged(3.4, shown: 0.5))
    XCTAssertEqual(gate.editingChanged(false, at: 10.1), 3.4)
    XCTAssertNil(gate.editingChanged(true, at: 10.3))
    XCTAssertNil(gate.valueChanged(3.4, shown: 3.42))
    XCTAssertNil(gate.editingChanged(false, at: 10.3))
  }

  func testSeekGateSeeksOnADifferentPositionRightAfterARelease() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true, at: 0))
    XCTAssertNil(gate.valueChanged(1, shown: 0))
    XCTAssertEqual(gate.editingChanged(false, at: 0.1), 1)
    XCTAssertNil(gate.editingChanged(true, at: 0.2))
    XCTAssertNil(gate.valueChanged(2, shown: 1.1))
    XCTAssertEqual(gate.editingChanged(false, at: 0.3), 2)
  }

  func testUnmovedDragCommitsNoSeek() {
    var gate = SeekCommitTracker()
    XCTAssertNil(gate.editingChanged(true))
    XCTAssertNil(gate.editingChanged(false))
  }

  func testPanelOwnsArrowsWhenSoundIsPlayingAndFocusIsNotATextFieldOrAList() {
    XCTAssertTrue(HistoryKeyboardPolicy.shouldSeekWithArrows(focus: .nothing, playing: true))
    XCTAssertTrue(HistoryKeyboardPolicy.shouldSeekWithArrows(focus: .control, playing: true))
    XCTAssertFalse(HistoryKeyboardPolicy.shouldSeekWithArrows(focus: .textInput, playing: true))
    XCTAssertFalse(HistoryKeyboardPolicy.shouldSeekWithArrows(focus: .list, playing: true))
    XCTAssertFalse(HistoryKeyboardPolicy.shouldSeekWithArrows(focus: .nothing, playing: false))
    XCTAssertFalse(HistoryKeyboardPolicy.shouldSeekWithArrows(focus: .control, playing: false))
  }

  @MainActor
  func testClickLogDescribesFocusAndViewWithoutTranscript() {
    let detail = HistoryKeyboardPolicy.describeHistoryClick(
      focus: .textInput, hit: NSSlider(), released: true)
    XCTAssertEqual(detail, "focus=textInput hit=NSSlider released=true")
    XCTAssertEqual(
      HistoryKeyboardPolicy.describeHistoryClick(focus: .nothing, hit: nil, released: false),
      "focus=nothing hit=nil released=false")
  }

  @MainActor
  func testKeyboardFocusDistinguishesEditorsListsAndOtherControls() {
    let window = NSWindow(
      contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled],
      backing: .buffered, defer: true)
    let content = NSView()
    window.contentView = content
    let table = NSTableView()
    let cell = NSView()
    table.addSubview(cell)
    content.addSubview(table)
    let button = NSButton()
    content.addSubview(button)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: nil, in: window), .nothing)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: content, in: window), .nothing)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: NSTextView(), in: window), .textInput)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: table, in: window), .list)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: cell, in: window), .list)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: NSOutlineView(), in: window), .list)
    XCTAssertEqual(HistoryKeyboardPolicy.focusTarget(of: button, in: window), .control)
  }

  func testClickingOutsideEditorClearsFocus() {
    XCTAssertTrue(
      HistoryKeyboardPolicy.shouldClearTextFocus(focus: .textInput, clickInTextInput: false))
    XCTAssertFalse(
      HistoryKeyboardPolicy.shouldClearTextFocus(focus: .textInput, clickInTextInput: true))
    XCTAssertFalse(
      HistoryKeyboardPolicy.shouldClearTextFocus(focus: .control, clickInTextInput: false))
    XCTAssertFalse(
      HistoryKeyboardPolicy.shouldClearTextFocus(focus: .nothing, clickInTextInput: false))
  }

  private func document(
    microphoneFile: String?, segments: [TranscriptSegment]
  ) -> FileTranscript {
    var document = FileTranscript(source: "meeting", duration: 60)
    document.ownVoiceAudioFile = microphoneFile
    document.segments = segments
    return document
  }

  private func replyOfTheMicrophone(_ start: Double, _ end: Double) -> TranscriptSegment {
    TranscriptSegment(
      start: start, end: end, text: "x", speakerID: "me", channel: OwnVoice.channel)
  }

  func testMicrophoneTrackNeedsTheFileAndAReply() {
    XCTAssertNil(
      HistoryMicrophoneTrack(
        document: document(microphoneFile: nil, segments: [replyOfTheMicrophone(1, 2)])))
    XCTAssertNil(HistoryMicrophoneTrack(document: document(microphoneFile: "m.m4a", segments: [])))
    let system = TranscriptSegment(start: 1, end: 2, text: "x", speakerID: "1", channel: "system")
    XCTAssertNil(
      HistoryMicrophoneTrack(document: document(microphoneFile: "m.m4a", segments: [system])))
    let track = HistoryMicrophoneTrack(
      document: document(microphoneFile: "m.m4a", segments: [system, replyOfTheMicrophone(10, 12)]))
    XCTAssertEqual(track?.audioFile, "m.m4a")
    XCTAssertEqual(track?.intervals.count, 1)
    XCTAssertEqual(track?.intervals.first?.lowerBound ?? 0, 9.7, accuracy: 1e-9)
  }

  func testOpensTheMicrophoneOnlyWhenItsFileExists() throws {
    try makeFile("a.m4a")
    var opened: [ArchivedAudioSource] = []
    let fake = fake!
    let recorder = HistoryPlaybackController(
      directory: folder,
      open: {
        opened.append($0)
        return fake
      })
    let track = HistoryMicrophoneTrack(
      document: document(microphoneFile: "m.m4a", segments: [replyOfTheMicrophone(10, 12)]))
    try recorder.toggle(id: UUID(), audioFile: "a.m4a", microphone: track)
    XCTAssertNil(opened.last?.microphone, "the microphone file is missing")
    recorder.stop()

    try makeFile("m.m4a")
    try recorder.toggle(id: UUID(), audioFile: "a.m4a", microphone: track)
    XCTAssertEqual(opened.last?.microphone?.url.lastPathComponent, "m.m4a")
    XCTAssertEqual(opened.last?.microphone?.intervals, track?.intervals)
    recorder.stop()

    try recorder.toggle(id: UUID(), audioFile: "a.m4a")
    XCTAssertNil(opened.last?.microphone, "a record without a track plays as before")
  }

  func testSeekOfAPlayingMixKeepsThePlaybackAndJumps() throws {
    try makeFile("a.m4a")
    try makeFile("m.m4a")
    let id = UUID()
    let track = HistoryMicrophoneTrack(
      document: document(microphoneFile: "m.m4a", segments: [replyOfTheMicrophone(10, 12)]))
    try player.toggle(id: id, audioFile: "a.m4a", microphone: track)
    fake.stopped = false
    try player.seek(id: id, audioFile: "a.m4a", microphone: track, to: 30)
    XCTAssertEqual(fake.currentTime, 30)
    XCTAssertFalse(fake.stopped)
    XCTAssertTrue(player.isPlaying(id))
  }

  func testBrokenMicrophoneFileFallsBackToTheSystemTrackAtTheSamePosition() throws {
    try makeFile("a.m4a")
    try makeFile("m.m4a")
    var opened: [ArchivedAudioSource] = []
    let fake = fake!
    let recorder = HistoryPlaybackController(
      directory: folder,
      open: {
        opened.append($0)
        if $0.microphone != nil { throw CocoaError(.fileReadCorruptFile) }
        return fake
      })
    let id = UUID()
    let track = HistoryMicrophoneTrack(
      document: document(microphoneFile: "m.m4a", segments: [replyOfTheMicrophone(10, 12)]))
    try recorder.play(id: id, audioFile: "a.m4a", microphone: track, from: 30)
    XCTAssertEqual(opened.map { $0.microphone != nil }, [true, false])
    XCTAssertTrue(recorder.isPlaying(id))
    XCTAssertTrue(fake.started)
    XCTAssertEqual(fake.currentTime, 30)
    recorder.stop()
  }

  func testUnplayableSystemFileStillThrowsWhenTheMicrophoneIsSkipped() throws {
    try makeFile("a.m4a")
    try makeFile("m.m4a")
    let recorder = HistoryPlaybackController(
      directory: folder, open: { _ in throw CocoaError(.fileReadCorruptFile) })
    let track = HistoryMicrophoneTrack(
      document: document(microphoneFile: "m.m4a", segments: [replyOfTheMicrophone(10, 12)]))
    XCTAssertThrowsError(try recorder.toggle(id: UUID(), audioFile: "a.m4a", microphone: track))
    XCTAssertNil(recorder.playingRecordID)
  }

  func testReplyWithAChannelAndNoSpeakerGivesTheMicrophoneTrack() {
    let reply = TranscriptSegment(start: 10, end: 12, text: "x", channel: OwnVoice.channel)
    XCTAssertNotNil(
      HistoryMicrophoneTrack(document: document(microphoneFile: "m.m4a", segments: [reply])))
  }
}
