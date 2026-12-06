import AVFoundation
import DictApplication
import DictCore
import DictStorage
import Synchronization
import XCTest

@testable import DictLocalAI

final class AudioFaultTests: IsolatedTestCase {
  private func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("dict-fault-\(UUID().uuidString)", isDirectory: true)
  }

  private func recoverPendingAudio(in folder: URL) throws {
    let audioDirectory = HistoryAudioFile.directory(in: folder)
    let store = try RecordingStore(
      url: folder.appendingPathComponent("recordings.sqlite3"), audioDirectory: audioDirectory,
      activeAudio: { HistoryAudioFile.active })
    try store.recoverPendingAudio { name in
      HistoryAudioFile.isDecodable(audioDirectory.appendingPathComponent(name))
    }
  }

  private func noise(seconds: Int) -> [Float] {
    var generator = SystemRandomNumberGenerator()
    return (0..<(16_000 * seconds)).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
  }

  private func decode(_ url: URL) throws -> (frames: Int, peak: Float) {
    let file = try AVAudioFile(forReading: url)
    let capacity = AVAudioFrameCount(max(file.length, 1))
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity))
    try file.read(into: buffer)
    let samples = UnsafeBufferPointer(
      start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    return (Int(buffer.frameLength), samples.map(abs).max() ?? 0)
  }

  private func waitForBytes(_ url: URL, atLeast bytes: Int) {
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
      let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
      if (size ?? 0) >= bytes { return }
      Thread.sleep(forTimeInterval: 0.05)
    }
    XCTFail("The audio file did not reach \(bytes) bytes in 10 s")
  }

  private func logText() throws -> String {
    try String(contentsOf: XCTUnwrap(DiagnosticLog.shared.activeLogURL), encoding: .utf8)
  }

  func testAudioFileThatCannotBeCreatedIsSkippedAndLeavesNothingActive() throws {
    let folder = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let blocker = folder.appendingPathComponent("Audio")
    try Data("not a folder".utf8).write(to: blocker)
    let before = HistoryAudioFile.active

    XCTAssertNil(HistoryAudioFile.make(kind: .dictation, directory: blocker))
    XCTAssertNil(HistoryAudioFile.save(noise(seconds: 1), directory: blocker))
    XCTAssertEqual(HistoryAudioFile.active, before)
  }

  func testAudioFileInAReadOnlyFolderIsSkipped() throws {
    let folder = temporaryFolder()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
      try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    let before = HistoryAudioFile.active

    XCTAssertNil(HistoryAudioFile.make(kind: .meeting, directory: folder))
    XCTAssertEqual(HistoryAudioFile.active, before)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
  }

  func testLowSpaceStopsTheAudioEarlyAndTheStoredPartDecodes() throws {
    try TinyVolume.with(megabytes: 8) { volume in
      let audio = try HistoryAudioFile(
        kind: .meeting, directory: volume.mount, finalizationReserve: 100_000)
      let url = volume.mount.appendingPathComponent(audio.name)
      audio.write(noise(seconds: 5), at: 0)
      waitForBytes(url, atLeast: 100_000)
      try volume.fill(leaving: 150_000)
      audio.write(noise(seconds: 30), at: 5)
      audio.write(noise(seconds: 1), at: 40)

      XCTAssertTrue(audio.finalizeSynchronously())
      let decoded = try decode(url)
      XCTAssertEqual(decoded.frames, 80_000)
      XCTAssertGreaterThan(decoded.peak, 0.1)
      XCTAssertTrue(try logText().contains("stopped_low_space kind=meeting"))
      try volume.freeFiller()
    }
  }

  func testUnevenBuffersNeverWriteMoreThanTheCheckedBudget() throws {
    try TinyVolume.with(megabytes: 8) { volume in
      let audio = try HistoryAudioFile(
        kind: .meeting, directory: volume.mount, finalizationReserve: 100_000)
      let url = volume.mount.appendingPathComponent(audio.name)
      try volume.fill(leaving: 360_000)
      audio.write(noise(seconds: 4), at: 0)
      audio.write(noise(seconds: 3), at: 4)
      audio.write(noise(seconds: 2), at: 7)

      XCTAssertTrue(audio.finalizeSynchronously())
      XCTAssertEqual(try decode(url).frames, 80_000)
      XCTAssertTrue(try logText().contains("stopped_low_space kind=meeting"))
      try volume.freeFiller()
    }
  }

  func testShortDictationIsSavedWhenFreeSpaceIsSmallButEnough() throws {
    try TinyVolume.with(megabytes: 8) { volume in
      try volume.fill(leaving: 3_000_000)
      let audio = try XCTUnwrap(HistoryAudioFile.save(noise(seconds: 1), directory: volume.mount))
      XCTAssertTrue(audio.finalizeSynchronously())
      let decoded = try decode(volume.mount.appendingPathComponent(audio.name))
      XCTAssertEqual(decoded.frames, 16_000)
      XCTAssertGreaterThan(decoded.peak, 0.1)
      try volume.freeFiller()
    }
  }

  func testNoRoomForTheFirstPortionMeansNoAudioFileAndNoReference() throws {
    try TinyVolume.with(megabytes: 8) { volume in
      try volume.fill(leaving: 500_000)
      let folder = volume.mount.appendingPathComponent("Audio")

      XCTAssertNil(HistoryAudioFile.save(noise(seconds: 1), directory: folder))
      XCTAssertNil(HistoryAudioFile.make(kind: .meeting, directory: folder))
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
      try volume.freeFiller()
    }
  }

  private func writeSource(seconds: Int, in folder: URL) throws -> URL {
    let url = folder.appendingPathComponent("source.wav")
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    for _ in 0..<seconds {
      let samples = noise(seconds: 1)
      let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
      buffer.frameLength = 16_000
      buffer.floatChannelData![0].update(from: samples, count: 16_000)
      try file.write(from: buffer)
    }
    return url
  }

  func testImportStopsWhenSpaceRunsOutAndKeepsTheDecodablePart() throws {
    let work = temporaryFolder()
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let source = try writeSource(seconds: 180, in: work)
    try TinyVolume.with(megabytes: 8) { volume in
      try volume.fill(leaving: 2_500_000)
      nonisolated(unsafe) var unreadable: String?
      let audio = try XCTUnwrap(
        HistoryAudioFile.copy(
          from: source, directory: volume.mount, onStored: { unreadable = $0 }))
      XCTAssertTrue(audio.finalizeSynchronously())

      let decoded = try decode(volume.mount.appendingPathComponent(audio.name))
      XCTAssertGreaterThan(decoded.frames, 16_000)
      XCTAssertLessThan(decoded.frames, 180 * 16_000)
      XCTAssertEqual(unreadable, audio.name)
      XCTAssertTrue(try logText().contains("copy_stopped reason=low_space kind=file"))
      try volume.freeFiller()
    }
  }

  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    private var errors: [Error] = []
    func add(_ name: String) { lock.withLock { names.append(name) } }
    func add(_ error: Error) { lock.withLock { errors.append(error) } }
    var all: [String] { lock.withLock { names } }
    var failures: [Error] { lock.withLock { errors } }
  }

  private func savedRecord(_ store: RecordingStore, category: RecordingCategory) throws -> UUID {
    var document = FileTranscript(source: "Fault", duration: 2)
    document.segments = [TranscriptSegment(start: 0, end: 1, text: "kept text")]
    document.complete = true
    document.processedUntil = 2
    return try store.create(document, category: category)
  }

  private func assertTextWithoutAudioLink(_ database: URL, id: UUID) throws {
    let reread = try RecordingStore(url: database)
    let loaded = try XCTUnwrap(reread.load(id))
    XCTAssertEqual(loaded.segments.map(\.text), ["kept text"])
    XCTAssertNil(loaded.audioFile)
  }

  private func linker(
    _ store: RecordingStore, id: UUID, calls: Calls
  ) -> @Sendable (String) throws -> Void {
    { name in
      calls.add(name)
      do { try store.setAudioReference(id: id, name: name) } catch {
        calls.add(error)
        throw error
      }
    }
  }

  private func primaryCode(_ error: Error?) -> Int32? {
    (error as? RecordingStorageError)?.code.map { $0 & 0xff }
  }

  func testImportThatKeepsNothingNeverLinksTheSavedRecord() throws {
    let work = temporaryFolder()
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let source = try writeSource(seconds: 2, in: work)
    let database = work.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let id = try savedRecord(store, category: .file)
    let calls = Calls()

    let audio = try XCTUnwrap(
      HistoryAudioFile.copy(
        from: source, limitSeconds: 0, directory: work.appendingPathComponent("Audio"),
        onStored: linker(store, id: id, calls: calls)))
    XCTAssertFalse(audio.finalizeSynchronously())

    XCTAssertEqual(calls.all, [])
    try assertTextWithoutAudioLink(database, id: id)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(
        atPath: work.appendingPathComponent("Audio").path), [])
  }

  func testDictationRefusedBeforeItsFirstFrameNeverLinksTheSavedRecord() throws {
    try TinyVolume.with(megabytes: 8) { volume in
      let database = volume.mount.appendingPathComponent("recordings.sqlite3")
      let store = try RecordingStore(url: database)
      let id = try savedRecord(store, category: .dictation)
      let calls = Calls()
      let audio = try HistoryAudioFile(
        kind: .dictation, directory: volume.mount.appendingPathComponent("Audio"),
        finalizationReserve: 100_000, onStored: linker(store, id: id, calls: calls))
      try volume.fill(leaving: 150_000)
      audio.write(noise(seconds: 1), at: 0)
      XCTAssertFalse(audio.finalizeSynchronously())

      XCTAssertEqual(calls.all, [])
      try assertTextWithoutAudioLink(database, id: id)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: volume.mount.appendingPathComponent("Audio/\(audio.name)").path))
      try volume.freeFiller()
    }
  }

  func testFileCutRightAfterTheEncoderReleasedItIsNotLinkedAndNotKept() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let database = work.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let id = try savedRecord(store, category: .meeting)
    let calls = Calls()
    let folder = work.appendingPathComponent("Audio")
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: folder, onStored: linker(store, id: id, calls: calls),
      afterRelease: { url in
        try? FileHandle(forWritingTo: url).truncate(atOffset: 100)
      })
    audio.write(noise(seconds: 2), at: 0)
    audio.waitForWrites()

    XCTAssertFalse(audio.finalizeSynchronously())
    XCTAssertEqual(calls.all, [])
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    XCTAssertTrue(try logText().contains("close_failed kind=meeting"))
    try assertTextWithoutAudioLink(database, id: id)
  }

  private final class FailingFinishOutput: HistoryAudioOutput {
    struct Refused: Error {}
    private let inner: AssetWriterAudioOutput
    init(url: URL) throws { inner = try AssetWriterAudioOutput(url: url, realTime: true) }
    func append(_ samples: ArraySlice<Float>, atFrame frame: Int64) throws {
      try inner.append(samples, atFrame: frame)
    }
    func finish() -> HistoryAudioFinish {
      _ = inner.finish()
      return .failed(Refused())
    }
    func cancel() { inner.cancel() }
  }

  private func failedFinishFile(
    store: RecordingStore, work: URL, calls: Calls
  ) throws -> (HistoryAudioFile, UUID) {
    let id = try savedRecord(store, category: .meeting)
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: work.appendingPathComponent("Audio"),
      onStored: linker(store, id: id, calls: calls),
      makeOutput: { url, _ in try FailingFinishOutput(url: url) })
    try store.setAudioInProgress(id: id, name: audio.name)
    audio.write(noise(seconds: 2), at: 0)
    audio.waitForWrites()
    XCTAssertFalse(audio.finalizeSynchronously())
    return (audio, id)
  }

  func testFailedFinishKeepsTheFileAndThePendingNameAndRecoveryLinksADecodableRemainder() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let calls = Calls()
    let (audio, id) = try failedFinishFile(store: store, work: work, calls: calls)

    XCTAssertEqual(calls.all, [])
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: work.appendingPathComponent("Audio/\(audio.name)").path))
    XCTAssertNil(try store.load(id)?.audioFile)
    XCTAssertEqual(try store.load(id)?.audioFileInProgress, audio.name)
    XCTAssertFalse(HistoryAudioFile.active.contains(audio.name))
    XCTAssertTrue(try logText().contains("finish_failed kind=meeting"))

    try recoverPendingAudio(in: work)
    XCTAssertEqual(try store.load(id)?.audioFile, audio.name)
    XCTAssertNil(try store.load(id)?.audioFileInProgress)
  }

  func testFailedFinishWithAnUnreadableRemainderGetsNoLinkAtRecovery() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let calls = Calls()
    let (audio, id) = try failedFinishFile(store: store, work: work, calls: calls)
    let url = work.appendingPathComponent("Audio/\(audio.name)")
    try FileHandle(forWritingTo: url).truncate(atOffset: 100)

    try recoverPendingAudio(in: work)
    XCTAssertNil(try store.load(id)?.audioFile)
    XCTAssertNil(try store.load(id)?.audioFileInProgress)
  }

  private final class RefusingOutput: HistoryAudioOutput {
    struct Refused: Error {}
    private let inner: AssetWriterAudioOutput
    private let url: URL
    private let refuseCall: Int
    private let writerFails: Bool
    private var calls = 0
    init(url: URL, refuseCall: Int, writerFails: Bool) throws {
      inner = try AssetWriterAudioOutput(url: url, realTime: true)
      self.url = url
      self.refuseCall = refuseCall
      self.writerFails = writerFails
    }
    func append(_ samples: ArraySlice<Float>, atFrame frame: Int64) throws {
      calls += 1
      guard calls == refuseCall else { return try inner.append(samples, atFrame: frame) }
      if writerFails {
        let deadline = Date().addingTimeInterval(10)
        while !HistoryAudioFile.isDecodable(url), Date() < deadline {
          Thread.sleep(forTimeInterval: 0.05)
        }
      }
      throw Refused()
    }
    func finish() -> HistoryAudioFinish {
      writerFails ? .failed(Refused()) : inner.finish()
    }
    func cancel() { inner.cancel() }
  }

  func testRefusedBufferWithAHealthyWriterKeepsEveryAcceptedSecond() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let id = try savedRecord(store, category: .meeting)
    let calls = Calls()
    let folder = work.appendingPathComponent("Audio")
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: folder, onStored: linker(store, id: id, calls: calls),
      makeOutput: { url, _ in try RefusingOutput(url: url, refuseCall: 3, writerFails: false) })
    for second in 0..<5 { audio.write(noise(seconds: 1), at: Double(second)) }

    XCTAssertTrue(audio.finalizeSynchronously())
    XCTAssertEqual(calls.all, [audio.name])
    XCTAssertEqual(try decode(folder.appendingPathComponent(audio.name)).frames, 32_000)
    XCTAssertTrue(try logText().contains("write_failed kind=meeting"))
  }

  func testWriterThatFailsKeepsTheDecodableFragmentsAndLinksThem() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let id = try savedRecord(store, category: .meeting)
    let calls = Calls()
    let folder = work.appendingPathComponent("Audio")
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: folder, onStored: linker(store, id: id, calls: calls),
      makeOutput: { url, _ in try RefusingOutput(url: url, refuseCall: 12, writerFails: true) })
    for second in 0..<14 { audio.write(noise(seconds: 1), at: Double(second)) }

    XCTAssertTrue(audio.finalizeSynchronously())
    let frames = try decode(folder.appendingPathComponent(audio.name)).frames
    XCTAssertGreaterThanOrEqual(frames, 4 * 16_000)
    XCTAssertLessThanOrEqual(frames, 11 * 16_000)
    XCTAssertEqual(calls.all, [audio.name])
    XCTAssertEqual(try store.load(id)?.audioFile, audio.name)
  }

  private final class SlowFinishOutput: HistoryAudioOutput {
    private let inner: AssetWriterAudioOutput
    private let gate: DispatchSemaphore
    init(url: URL, gate: DispatchSemaphore) throws {
      inner = try AssetWriterAudioOutput(url: url, realTime: true)
      self.gate = gate
    }
    func append(_ samples: ArraySlice<Float>, atFrame frame: Int64) throws {
      try inner.append(samples, atFrame: frame)
    }
    func finish() -> HistoryAudioFinish {
      let gate = gate
      return .timedOut(untilDone: { gate.wait() })
    }
    func cancel() { inner.cancel() }
  }

  func testFinishThatTimesOutKeepsTheFileProtectedUntilTheWriterEnds() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let database = work.appendingPathComponent("recordings.sqlite3")
    let folder = work.appendingPathComponent("Audio")
    let store = try RecordingStore(
      url: database, audioDirectory: folder, activeAudio: { HistoryAudioFile.active })
    let id = try savedRecord(store, category: .meeting)
    let calls = Calls()
    let touched = Mutex(false)
    let gate = DispatchSemaphore(value: 0)
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: folder, onStored: linker(store, id: id, calls: calls),
      afterRelease: { _ in touched.withLock { $0 = true } },
      makeOutput: { url, _ in try SlowFinishOutput(url: url, gate: gate) })
    try store.setAudioInProgress(id: id, name: audio.name)
    audio.write(noise(seconds: 2), at: 0)
    audio.waitForWrites()

    XCTAssertFalse(audio.finalizeSynchronously())
    XCTAssertEqual(calls.all, [])
    XCTAssertFalse(touched.withLock { $0 }, "The file must not be examined")
    XCTAssertTrue(try logText().contains("finish_timeout kind=meeting"))
    XCTAssertTrue(HistoryAudioFile.active.contains(audio.name))
    let url = folder.appendingPathComponent(audio.name)

    _ = try store.clearSavedAudio(active: { HistoryAudioFile.active })
    XCTAssertEqual(try store.load(id)?.audioFileInProgress, audio.name)
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    try store.delete(id)
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

    gate.signal()
    let deadline = Date().addingTimeInterval(5)
    while HistoryAudioFile.active.contains(audio.name), Date() < deadline {
      Thread.sleep(forTimeInterval: 0.02)
    }
    XCTAssertFalse(HistoryAudioFile.active.contains(audio.name))
  }

  func testAFinishAfterACancelledWriterReportsAFailureNotACompletion() throws {
    let url = temporaryFolder().appendingPathExtension("m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    let output = try AssetWriterAudioOutput(url: url, realTime: true)
    try output.append(noise(seconds: 1)[...], atFrame: 0)
    output.cancel()
    guard case .failed = output.finish() else { return XCTFail("Expected a failure") }
  }

  func testNameIsPendingBeforeTheFirstFrameAndClearedByTheLink() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let id = try savedRecord(store, category: .dictation)
    let opened = Mutex<[String]>([])
    let release = DispatchSemaphore(value: 0)
    let folder = work.appendingPathComponent("Audio")
    let audio = try HistoryAudioFile(
      kind: .dictation, directory: folder,
      onStored: { name in try store.setAudioReference(id: id, name: name) },
      onOpened: { name in
        opened.withLock { $0.append(name) }
        release.wait()
        try store.setAudioInProgress(id: id, name: name)
      })
    audio.write(noise(seconds: 1), at: 0)
    audio.close(linking: { name in try store.setAudioReference(id: id, name: name) })
    XCTAssertEqual(try store.load(id)?.audioFileInProgress, nil)
    release.signal()
    audio.finalizeBeforeExit()

    XCTAssertEqual(opened.withLock { $0 }, [audio.name])
    XCTAssertEqual(try store.load(id)?.audioFile, audio.name)
    XCTAssertNil(try store.load(id)?.audioFileInProgress)
  }

  func testLostLinkLeavesAPendingNameThatRecoveryLinksAfterTheNextStart() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let id = try savedRecord(store, category: .dictation)
    let folder = work.appendingPathComponent("Audio")
    let audio = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 2), directory: folder,
        onStored: { _ in throw RecordingStorageError(message: "busy", code: 5) },
        onOpened: { name in try store.setAudioInProgress(id: id, name: name) }))
    audio.finalizeBeforeExit()
    XCTAssertNil(try store.load(id)?.audioFile)
    XCTAssertEqual(try store.load(id)?.audioFileInProgress, audio.name)

    try recoverPendingAudio(in: work)
    XCTAssertEqual(try store.load(id)?.audioFile, audio.name)
    XCTAssertNil(try store.load(id)?.audioFileInProgress)
  }

  func testFileStaysProtectedFromCleanupUntilItsLinkIsWritten() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let id = try savedRecord(store, category: .meeting)
    let linkStarted = DispatchSemaphore(value: 0)
    let releaseLink = DispatchSemaphore(value: 0)
    let audio = try HistoryAudioFile(
      kind: .meeting, directory: work.appendingPathComponent("Audio"),
      onStored: { name in
        linkStarted.signal()
        releaseLink.wait()
        try store.setAudioReference(id: id, name: name)
      })
    audio.write(noise(seconds: 1), at: 0)
    audio.close()
    linkStarted.wait()

    XCTAssertTrue(HistoryAudioFile.active.contains(audio.name))
    releaseLink.signal()
    audio.finalizeBeforeExit()
    XCTAssertFalse(HistoryAudioFile.active.contains(audio.name))
    XCTAssertEqual(try store.load(id)?.audioFile, audio.name)
  }

  func testQuitWaitsForEveryPendingLinkNotOnlyTheLatestFile() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let database = work.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let slowID = try savedRecord(store, category: .file)
    let fastID = try savedRecord(store, category: .dictation)
    let folder = work.appendingPathComponent("Audio")
    let slow = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 1), directory: folder,
        onStored: { name in
          Thread.sleep(forTimeInterval: 0.7)
          try store.setAudioReference(id: slowID, name: name)
        }))
    let fast = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 1), directory: folder,
        onStored: { name in try store.setAudioReference(id: fastID, name: name) }))

    HistoryAudioFile.finalizeAllBeforeExit()
    let reread = try RecordingStore(url: database)
    XCTAssertEqual(try reread.load(slowID)?.audioFile, slow.name)
    XCTAssertEqual(try reread.load(fastID)?.audioFile, fast.name)
  }

  func testLinkIsWrittenOnlyAfterTheFileIsClosedAndReadable() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let database = work.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let id = try savedRecord(store, category: .dictation)
    let folder = work.appendingPathComponent("Audio")
    let readable = Mutex<Int64?>(nil)
    let audio = try HistoryAudioFile(
      kind: .dictation, directory: folder,
      onStored: { name in
        readable.withLock {
          $0 = (try? AVAudioFile(forReading: folder.appendingPathComponent(name)))?.length
        }
        try store.setAudioReference(id: id, name: name)
      })
    audio.write(noise(seconds: 1), at: 0)
    audio.waitForWrites()
    XCTAssertNil(try store.load(id)?.audioFile, "Open file must not be linked")

    XCTAssertTrue(audio.finalizeSynchronously())
    XCTAssertEqual(readable.withLock { $0 }, 16_000)
    XCTAssertEqual(try store.load(id)?.audioFile, audio.name)
    XCTAssertEqual(try store.load(id)?.segments.map(\.text), ["kept text"])
  }

  func testFullDiskAtLinkTimeLeavesTheRecordWithoutLinkAndKeepsTheClosedFile() throws {
    try TinyVolume.with { volume in
      let database = volume.mount.appendingPathComponent("recordings.sqlite3")
      let store = try RecordingStore(url: database)
      let id = try savedRecord(store, category: .dictation)
      let calls = Calls()
      let work = temporaryFolder()
      defer { try? FileManager.default.removeItem(at: work) }
      let audio = try HistoryAudioFile(
        kind: .dictation, directory: work.appendingPathComponent("Audio"),
        onStored: linker(store, id: id, calls: calls))
      audio.write(noise(seconds: 1), at: 0)
      audio.waitForWrites()
      try volume.fill()

      XCTAssertTrue(audio.finalizeSynchronously())
      XCTAssertEqual(calls.all, [audio.name])
      XCTAssertEqual(primaryCode(calls.failures.first), 13)
      XCTAssertTrue(try logText().contains("link_failed kind=dictation"))
      try volume.freeFiller()
      try assertTextWithoutAudioLink(database, id: id)
      XCTAssertEqual(
        try decode(work.appendingPathComponent("Audio/\(audio.name)")).frames, 16_000)
    }
  }

  func testLockedDatabaseAtLinkTimeNeverBlocksTheCallerAndLeavesNoLink() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let database = work.appendingPathComponent("recordings.sqlite3")
    let store = try RecordingStore(url: database)
    let id = try savedRecord(store, category: .dictation)
    let calls = Calls()
    let holder = try SQLiteLockHolder(database: database)
    defer { holder.release() }

    let began = Date()
    let audio = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 1), directory: work.appendingPathComponent("Audio"),
        onStored: linker(store, id: id, calls: calls)))
    XCTAssertLessThan(Date().timeIntervalSince(began), 1)

    audio.finalizeBeforeExit()
    XCTAssertEqual(calls.all, [audio.name])
    XCTAssertEqual(primaryCode(calls.failures.first), 5)
    holder.release()
    try assertTextWithoutAudioLink(database, id: id)
    XCTAssertEqual(
      try decode(work.appendingPathComponent("Audio/\(audio.name)")).frames, 16_000)
  }

  func testQuitWaitsForALinkThatIsStillRunning() throws {
    let linked = Mutex(false)
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let audio = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 1), directory: work,
        onStored: { _ in
          Thread.sleep(forTimeInterval: 0.5)
          linked.withLock { $0 = true }
        }))
    audio.finalizeBeforeExit()
    XCTAssertTrue(linked.withLock { $0 })
  }

  func testLinkToAMissingRecordRemovesTheFileThatNothingOwns() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let calls = Calls()
    let audio = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 1), directory: work.appendingPathComponent("Audio"),
        onStored: linker(store, id: UUID(), calls: calls)))
    audio.finalizeBeforeExit()

    XCTAssertEqual((calls.failures.first as? RecordingStorageError)?.kind, .missingRecord)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: work.appendingPathComponent("Audio/\(audio.name)").path))
  }

  func testLinkThatFailsToReadTheDatabaseKeepsTheClosedFile() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let audio = try XCTUnwrap(
      HistoryAudioFile.save(
        noise(seconds: 1), directory: work,
        onStored: { _ in throw RecordingStorageError(message: "disk I/O", code: 10) }))
    audio.finalizeBeforeExit()

    XCTAssertTrue(
      FileManager.default.fileExists(atPath: work.appendingPathComponent(audio.name).path))
  }

  func testStoreLinksOnlyTheNamedRecordAndKeepsItsText() throws {
    let work = temporaryFolder()
    defer { try? FileManager.default.removeItem(at: work) }
    let store = try RecordingStore(url: work.appendingPathComponent("recordings.sqlite3"))
    let first = try savedRecord(store, category: .dictation)
    let second = try savedRecord(store, category: .dictation)

    try store.setAudioReference(id: first, name: "a.m4a")
    XCTAssertEqual(try store.load(first)?.audioFile, "a.m4a")
    XCTAssertNil(try store.load(second)?.audioFile)
    XCTAssertEqual(try store.load(first)?.segments.count, 1)
    XCTAssertThrowsError(try store.setAudioReference(id: UUID(), name: "b.m4a")) {
      XCTAssertEqual(($0 as? RecordingStorageError)?.kind, .missingRecord)
    }
  }
}
