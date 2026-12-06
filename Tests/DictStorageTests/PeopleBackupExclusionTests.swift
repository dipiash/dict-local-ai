import Foundation

#if os(macOS)
  import XCTest

  @testable import DictStorage

  final class PeopleBackupExclusionTests: XCTestCase {
    private var base: URL!

    private var ownerDescriptor: Int32 = -1

    private func sweepFinishedRuns() throws {
      let home = FileManager.default.homeDirectoryForCurrentUser
      for name in try FileManager.default.contentsOfDirectory(atPath: home.path)
      where name.hasPrefix(".dict-local-ai-tmtest-") {
        let old = home.appendingPathComponent(name)
        let marker = old.appendingPathComponent("owner.lock").path
        let descriptor = open(marker, O_RDWR)
        guard descriptor >= 0 else { continue }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { continue }
        try FileManager.default.removeItem(at: old)
      }
    }

    override func setUpWithError() throws {
      try sweepFinishedRuns()
      let home = FileManager.default.homeDirectoryForCurrentUser
      base = home.appendingPathComponent(
        ".dict-local-ai-tmtest-\(getpid())-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
      ownerDescriptor = open(
        base.appendingPathComponent("owner.lock").path, O_CREAT | O_RDWR, 0o600)
      XCTAssertGreaterThanOrEqual(ownerDescriptor, 0, "The owner marker was not created")
      XCTAssertEqual(flock(ownerDescriptor, LOCK_EX | LOCK_NB), 0)
    }

    override func tearDownWithError() throws {
      try FileManager.default.removeItem(at: base)
      close(ownerDescriptor)
    }

    func testOnlyFoldersOfFinishedRunsAreSwept() throws {
      let home = FileManager.default.homeDirectoryForCurrentUser
      let dead = home.appendingPathComponent(".dict-local-ai-tmtest-1-\(UUID().uuidString)")
      let alive = home.appendingPathComponent(".dict-local-ai-tmtest-2-\(UUID().uuidString)")
      for folder in [dead, alive] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(
          atPath: folder.appendingPathComponent("owner.lock").path, contents: nil)
      }
      let held = open(alive.appendingPathComponent("owner.lock").path, O_RDWR)
      XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
      defer {
        close(held)
        try? FileManager.default.removeItem(at: alive)
      }
      try sweepFinishedRuns()
      XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path), "A finished run is swept")
      XCTAssertTrue(FileManager.default.fileExists(atPath: alive.path), "A live run is kept")
      XCTAssertTrue(FileManager.default.fileExists(atPath: base.path), "The own folder is kept")
    }

    private static func status(_ url: URL) throws -> String {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
      process.arguments = ["isexcluded", url.path]
      let output = Pipe()
      process.standardOutput = output
      process.standardError = Pipe()
      try process.run()
      let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      return text.hasPrefix("[Excluded]")
        ? "excluded" : text.hasPrefix("[Included]") ? "included" : text
    }

    private func requireWorkingControl() throws {
      try XCTSkipUnless(
        FileManager.default.isExecutableFile(atPath: "/usr/bin/tmutil"), "No tmutil")
      let control = base.appendingPathComponent("control.txt")
      try Data("x".utf8).write(to: control)
      try XCTSkipUnless(
        try Self.status(control) == "included",
        "The test folder is excluded by default, so the check would prove nothing")
    }

    private func everyFileIsExcluded(_ directory: URL, _ label: String) throws {
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      XCTAssertFalse(names.isEmpty, label)
      XCTAssertEqual(try Self.status(directory), "excluded", "\(label): folder")
      for name in names {
        XCTAssertEqual(
          try Self.status(directory.appendingPathComponent(name)), "excluded", "\(label): \(name)")
      }
    }

    func testFolderAndEveryFileInItAreExcludedIncludingFilesCreatedLater() throws {
      try requireWorkingControl()
      let sibling = base.appendingPathComponent("Other", isDirectory: true)
      try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
      try Data("x".utf8).write(to: sibling.appendingPathComponent("f"))
      XCTAssertEqual(try Self.status(sibling.appendingPathComponent("f")), "included", "Control")

      for mode in [PeopleJournalMode.wal, .delete] {
        let directory = base.appendingPathComponent("People-\(mode)", isDirectory: true)
        let keys = InMemoryVoiceKeyProvider()
        var store: PeopleStore? = try PeopleStore(
          directory: directory, keyProvider: keys, sealer: TestSealer(), journalMode: mode)
        try store?.registerModel(PeopleFixture.model)
        let person = try XCTUnwrap(try store?.createPerson(name: "TM"))
        XCTAssertTrue(PeopleDirectory.isExcludedFromBackup(directory))
        try everyFileIsExcluded(directory, "\(mode) after open")

        let journalSeen = PermissionBox()
        let journal = directory.appendingPathComponent("people.sqlite3-journal")
        store?.beforeCommit = {
          journalSeen.set((try? Self.status(journal)) == "excluded" ? 1 : 0)
        }
        try store?.addSample(
          person: person.id, modelID: PeopleFixture.model.modelID, vector: [1, 2, 3, 4],
          netSpeechSeconds: 9, source: .microphone, consent: PeopleFixture.consent)
        if mode == .delete {
          XCTAssertEqual(journalSeen.value, 1, "The -journal file was not excluded")
        }
        store?.close()
        store = nil

        let reopened = try PeopleStore(
          directory: directory, keyProvider: keys, sealer: TestSealer(), journalMode: mode)
        _ = try reopened.createPerson(name: "Later")
        try Data("later".utf8).write(to: directory.appendingPathComponent("created-later.bin"))
        try everyFileIsExcluded(directory, "\(mode) after reopen")
        if mode == .wal {
          let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
          XCTAssertTrue(names.contains("people.sqlite3-wal"), "\(names)")
        }
        reopened.close()
      }
    }

    func testAFolderThatAlreadyExistedIsExcludedWhenOpened() throws {
      try requireWorkingControl()
      let directory = base.appendingPathComponent("People", isDirectory: true)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      try Data("old".utf8).write(to: directory.appendingPathComponent("old.bin"))
      XCTAssertEqual(try Self.status(directory.appendingPathComponent("old.bin")), "included")
      let store = try PeopleStore(
        directory: directory, keyProvider: InMemoryVoiceKeyProvider(), sealer: TestSealer())
      store.close()
      XCTAssertEqual(try Self.status(directory.appendingPathComponent("old.bin")), "excluded")
      let mode = try XCTUnwrap(
        FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int)
      XCTAssertEqual(mode, 0o700)
    }
  }
#endif
