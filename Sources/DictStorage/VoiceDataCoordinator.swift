import DictApplication
import DictCore
import Foundation

public enum VoiceDataError: Error, Equatable, Sendable, LocalizedError {
  case anotherProcessIsPurging
  case mergeSourceHasSamples
  case sameProfile
  case linksRemain
  case keyStillPresent
  case folderRemains
  case deleteAllPending
  case personPurgePending
  case impactChanged(Int)

  public var errorDescription: String? {
    switch self {
    case .anotherProcessIsPurging: return "Another process is deleting voice data."
    case .mergeSourceHasSamples: return "Only a profile without samples can be merged."
    case .sameProfile: return "Choose two different profiles to merge."
    case .linksRemain: return "Links to the person remain in the history."
    case .keyStillPresent: return "The voice key record is still present."
    case .folderRemains: return "The People folder could not be removed."
    case .deleteAllPending: return "Deleting all voice data is not finished."
    case .personPurgePending: return "A deletion that covers this person is not finished."
    case .impactChanged: return "The number of affected records changed."
    }
  }
}

#if os(macOS)

  public enum PurgePhase: Sendable {
    case before, after
  }

  public struct ResumeOutcome: Equatable, Sendable {
    public let resumed: Int
    public let deferred: Bool
  }

  final class PurgeLock {
    private var descriptor: Int32
    private let path: String

    private init(descriptor: Int32, path: String) {
      self.descriptor = descriptor
      self.path = path
    }

    private static let ownersLock = NSLock()
    nonisolated(unsafe) private static var owners: [String: pthread_t] = [:]

    private static func openLockFile(_ lockURL: URL) -> Int32 {
      try? FileManager.default.createDirectory(
        at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      return open(lockURL.path, O_CREAT | O_RDWR, 0o600)
    }

    private static func ownedByCurrentThread(_ path: String) -> Bool {
      ownersLock.lock()
      defer { ownersLock.unlock() }
      guard let owner = owners[path] else { return false }
      return pthread_equal(owner, pthread_self()) != 0
    }

    static func acquire(for peopleDirectory: URL) -> PurgeLock? {
      let lockURL = PeopleDirectory.lockURL(for: peopleDirectory)
      let descriptor = openLockFile(lockURL)
      guard descriptor >= 0 else { return nil }
      guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        close(descriptor)
        return nil
      }
      ownersLock.lock()
      owners[lockURL.path] = pthread_self()
      ownersLock.unlock()
      return PurgeLock(descriptor: descriptor, path: lockURL.path)
    }

    static func shared<T>(
      for peopleDirectory: URL, timeoutMillis: Int, check: () throws -> Void, _ body: () throws -> T
    ) throws -> T {
      let lockURL = PeopleDirectory.lockURL(for: peopleDirectory)
      if ownedByCurrentThread(lockURL.path) { return try body() }
      let descriptor = openLockFile(lockURL)
      guard descriptor >= 0 else { throw PeopleStoreError.storage(code: Int32(errno)) }
      defer { close(descriptor) }
      let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMillis) / 1_000
      while flock(descriptor, LOCK_SH | LOCK_NB) != 0 {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw PeopleStoreError.busy }
        Thread.sleep(forTimeInterval: 0.01)
      }
      defer { flock(descriptor, LOCK_UN) }
      try check()
      return try body()
    }

    func release() {
      guard descriptor >= 0 else { return }
      Self.ownersLock.lock()
      Self.owners[path] = nil
      Self.ownersLock.unlock()
      flock(descriptor, LOCK_UN)
      close(descriptor)
      descriptor = -1
    }

    deinit { release() }
  }

  public final class VoiceDataCoordinator: @unchecked Sendable {
    public let directory: URL
    private let history: RecordingStore
    private let keyProvider: any VoiceKeyProvider
    private let sealer: any VoiceSampleSealer
    private let journalMode: PeopleJournalMode
    private let busyTimeoutMillis: Int
    private let onEvent: @Sendable (String, String) -> Void
    private let lock = NSRecursiveLock()
    private var store: PeopleStore?
    public var faultInjection: (@Sendable (PurgeScope, Int, PurgePhase) throws -> Void)?
    var competingWrite: (@Sendable (PurgeScope, Int) -> Void)?
    var beforeBegin: (@Sendable () -> Void)?

    public init(
      directory: URL, history: RecordingStore, keyProvider: any VoiceKeyProvider,
      sealer: any VoiceSampleSealer, journalMode: PeopleJournalMode = .wal,
      busyTimeoutMillis: Int = 5_000,
      onEvent: @escaping @Sendable (String, String) -> Void = { _, _ in }
    ) {
      self.directory = directory
      self.history = history
      self.keyProvider = keyProvider
      self.sealer = sealer
      self.journalMode = journalMode
      self.busyTimeoutMillis = busyTimeoutMillis
      self.onEvent = onEvent
    }

    public func people() throws -> PeopleStore {
      guard let opened = try openPeople(create: true) else { throw PeopleStoreError.notFound }
      return opened
    }

    public func existingPeople() throws -> PeopleStore? { try openPeople(create: false) }

    private func requirePeople() throws -> PeopleStore {
      guard let opened = try existingPeople() else { throw PeopleStoreError.notFound }
      return opened
    }

    private func openPeople(create: Bool) throws -> PeopleStore? {
      lock.lock()
      if let store, store.isCurrent {
        lock.unlock()
        return store
      }
      lock.unlock()
      if !create, !FileManager.default.fileExists(atPath: directory.path) { return nil }
      return try PurgeLock.shared(
        for: directory, timeoutMillis: busyTimeoutMillis, check: {},
        {
          lock.lock()
          defer { lock.unlock() }
          if let store, store.isCurrent { return store }
          store?.close()
          store = nil
          if !create, !FileManager.default.fileExists(atPath: directory.path) { return nil }
          let history = self.history
          let opened: PeopleStore
          do {
            opened = try PeopleStore(
              directory: directory, keyProvider: keyProvider, sealer: sealer,
              journalMode: journalMode, busyTimeoutMillis: busyTimeoutMillis, onEvent: onEvent,
              writeGuard: { person in
                let open = try history.unfinishedPurges()
                if open.contains(where: { $0.scope == .all }) {
                  throw VoiceDataError.deleteAllPending
                }
                if let person, open.contains(where: { $0.affects(person) }) {
                  throw VoiceDataError.personPurgePending
                }
              }, createIfMissing: create)
          } catch PeopleStoreError.notFound where !create {
            return nil
          }
          store = opened
          return opened
        })
    }

    public func closePeople() {
      lock.lock()
      defer { lock.unlock() }
      store?.close()
      store = nil
    }

    public static func isRetryable(_ error: Error) -> Bool {
      if let error = error as? PeopleStoreError { return error.isRetryable }
      if let error = error as? VoiceDataError { return error == .anotherProcessIsPurging }
      if let code = (error as? RecordingStorageError)?.code {
        return code & 0xFF == 5 || code & 0xFF == 6
      }
      return false
    }

    public func deletePerson(_ id: UUID, removeNames: Bool, expectedRecordings: Int? = nil) throws {
      _ = try perform(
        scope: .person, person: id, removeNames: removeNames, expectedImpact: expectedRecordings
      ) {
        guard try self.requirePeople().person(id: id) != nil else {
          throw PeopleStoreError.notFound
        }
        return id
      }
    }

    public func revokeSample(_ sample: UUID) throws {
      _ = try perform(scope: .samples, person: nil, sample: sample, removeNames: false) {
        guard let owner = try self.requirePeople().owner(of: sample) else {
          throw PeopleStoreError.notFound
        }
        return owner
      }
    }

    @discardableResult
    public func mergePeople(source: UUID, into target: UUID, expectedConflicts: Int? = nil) throws
      -> Int
    {
      guard source != target else { throw VoiceDataError.sameProfile }
      return try perform(
        scope: .merge, person: source, target: target, removeNames: false,
        expectedImpact: expectedConflicts
      ) {
        let people = try self.requirePeople()
        guard try people.person(id: source) != nil, try people.person(id: target) != nil else {
          throw PeopleStoreError.notFound
        }
        guard try people.samples(of: source).isEmpty else {
          throw VoiceDataError.mergeSourceHasSamples
        }
        return source
      }
    }

    public func deleteAllVoiceData(removeNames: Bool) throws {
      _ = try perform(scope: .all, person: nil, removeNames: removeNames)
    }

    @discardableResult
    public func resumePendingPurges() throws -> ResumeOutcome {
      guard let held = PurgeLock.acquire(for: directory) else {
        return ResumeOutcome(resumed: 0, deferred: true)
      }
      defer { held.release() }
      let pending = try history.unfinishedPurges()
      var resumed = 0
      for record in pending {
        _ = try execute(record)
        resumed += 1
      }
      return ResumeOutcome(resumed: resumed, deferred: false)
    }

    @discardableResult
    public func reconcileOrphanedAssignments() throws -> ReconcileOutcome {
      guard let held = PurgeLock.acquire(for: directory) else {
        throw VoiceDataError.anotherProcessIsPurging
      }
      defer { held.release() }
      if try history.unfinishedPurges().contains(where: { $0.scope == .all }) {
        return ReconcileOutcome(autoRemoved: 0, linksRemoved: 0)
      }
      let people = try existingPeople()
      return try history.removeOrphanedAssignments(isKnown: { try people?.person(id: $0) != nil })
    }

    var betweenPeopleAndHistory: (@Sendable () -> Void)?

    private func currentPerson(_ people: PeopleStore?, _ id: UUID) throws -> PersonRecord? {
      guard let people else { return nil }
      guard people.isCurrent else { throw PeopleStoreError.notFound }
      return try people.person(id: id)
    }

    public struct ShownSuggestion: Equatable, Sendable {
      public let runID: String
      public let modelID: String
      public init(runID: String, modelID: String) {
        self.runID = runID
        self.modelID = modelID
      }
    }

    private func eligible(
      _ people: PeopleStore?, _ person: UUID, suggestion: ShownSuggestion?
    ) throws -> Bool {
      guard let record = try currentPerson(people, person), record.enabled else { return false }
      guard let suggestion, let people else { return true }
      return try people.samples(of: person).contains { $0.modelID == suggestion.modelID }
    }

    public func assignManual(
      recording: UUID, slot: String, person: UUID, layoutHash: String,
      suggestion: ShownSuggestion? = nil
    ) throws {
      let people = try existingPeople()
      betweenPeopleAndHistory?()
      try history.assignManual(
        recording: recording, slot: slot, person: person, layoutHash: layoutHash,
        suggestionRun: suggestion?.runID,
        personEligible: { try self.eligible(people, person, suggestion: suggestion) })
    }

    public func rejectCandidate(
      recording: UUID, slot: String, person: UUID, layoutHash: String,
      suggestion: ShownSuggestion? = nil
    ) throws {
      let people = try existingPeople()
      betweenPeopleAndHistory?()
      try history.rejectCandidate(
        recording: recording, slot: slot, person: person, layoutHash: layoutHash,
        suggestionRun: suggestion?.runID,
        personEligible: { try self.eligible(people, person, suggestion: suggestion) })
    }

    public func confirmStaleAssignments(
      recording: UUID, slot: String, layoutHash: String, expecting: Set<String>,
      names: [UUID: String]
    ) throws {
      let people = try existingPeople()
      betweenPeopleAndHistory?()
      try history.confirmStaleAssignments(
        recording: recording, slot: slot, layoutHash: layoutHash, expecting: expecting,
        person: { id in
          guard let record = try self.currentPerson(people, id) else { return .missing }
          return record.enabled && names[id] == record.displayName ? .eligible : .refused
        })
    }

    public func createPersonForSlot(
      name: String, recording: UUID, slot: String, layoutHash: String
    ) throws -> PersonRecord {
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw PeopleStoreError.invalid("display_name")
      }
      try history.validateSlot(recording: recording, slot: slot, layoutHash: layoutHash)
      return try people().createPerson(name: name)
    }

    public func createPersonAndAssign(
      name: String, recording: UUID, slot: String, layoutHash: String
    ) throws -> PersonRecord {
      let person = try createPersonForSlot(
        name: name, recording: recording, slot: slot, layoutHash: layoutHash)
      try assignManual(recording: recording, slot: slot, person: person.id, layoutHash: layoutHash)
      return person
    }

    public func commitAutoResult(
      _ run: MatchingRun, person: UUID, expectedGeneration: Int, modelID: String, mode: AutoMode
    ) throws {
      let people = try existingPeople()
      try history.commitAutoResult(
        run, person: person, mode: mode,
        personEligible: {
          guard let people, modelID == run.modelID,
            let record = try self.currentPerson(people, person),
            record.enabled, record.generation == expectedGeneration
          else { return false }
          return try people.models().first { $0.modelID == modelID }?.status == .active
        })
    }

    private func perform(
      scope: PurgeScope, person: UUID?, sample: UUID? = nil, target: UUID? = nil, removeNames: Bool,
      expectedImpact: Int? = nil, prepare: () throws -> UUID? = { nil }
    ) throws -> Int {
      guard let held = PurgeLock.acquire(for: directory) else {
        throw VoiceDataError.anotherProcessIsPurging
      }
      defer { held.release() }
      let checked = try prepare()
      beforeBegin?()
      let record = try history.beginPurge(
        scope: scope, person: person ?? checked, sample: sample, target: target,
        removeNames: removeNames, expectedImpact: expectedImpact)
      return try execute(record)
    }

    private func lastStep(_ scope: PurgeScope) -> Int {
      switch scope {
      case .person: return 5
      case .samples, .merge: return 3
      case .all: return 4
      }
    }

    @discardableResult
    private func execute(_ record: PurgeRecord) throws -> Int {
      let start = ProcessInfo.processInfo.systemUptime
      var contradictions = 0
      do {
        let last = lastStep(record.scope)
        if record.step < last {
          for step in (record.step + 1)...last {
            try faultInjection?(record.scope, step, .before)
            competingWrite?(record.scope, step)
            if let found = try work(record, step) { contradictions = found }
            try faultInjection?(record.scope, step, .after)
            if step < last { try history.advancePurge(record.id, to: step) }
          }
        }
        try history.finishPurge(record.id)
        let millis = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        onEvent("people_purge_ok", "scope=\(record.scope.rawValue) ms=\(millis)")
        return contradictions
      } catch {
        let millis = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        onEvent(
          "people_purge_failed",
          "scope=\(record.scope.rawValue) ms=\(millis) error_type=\(type(of: error))")
        throw error
      }
    }

    private func work(_ record: PurgeRecord, _ step: Int) throws -> Int? {
      switch (record.scope, step) {
      case (.person, 2):
        if let person = record.personID {
          try existingPeople()?.lockForPurge(person, operation: record.id)
        }
      case (.person, 3):
        if let person = record.personID {
          try cleanHistory(of: person, removeNames: record.removeNames)
        }
      case (.person, 4):
        guard let person = record.personID else { break }
        if try history.assignmentRows(person: person) > 0 {
          try cleanHistory(of: person, removeNames: record.removeNames)
        }
        try existingPeople()?.removePerson(person)
      case (.person, 5):
        guard let person = record.personID else { break }
        let remaining = try history.assignmentRows(person: person)
        if remaining > 0 {
          try history.removeAutoAndRejects(person: person)
          try history.unlinkManualAssignments(person: person, names: [:])
          onEvent("people_purge_anomaly", "count=\(remaining)")
        }
      case (.samples, 2):
        if let sample = record.sampleID { try existingPeople()?.removeSample(sample) }
      case (.samples, 3):
        if let person = record.personID { try history.removeAutoAssignments(person: person) }
      case (.merge, 2):
        if let source = record.personID, let target = record.targetPersonID {
          return try history.mergeAssignments(source: source, target: target).contradictions
        }
      case (.merge, 3):
        if let source = record.personID { try existingPeople()?.removePerson(source) }
      case (.all, 2):
        try cleanAllHistory(removeNames: record.removeNames)
      case (.all, 3):
        try removeFolder()
      case (.all, 4):
        try removeFolder()
        try keyProvider.delete(keyID: PeopleStore.currentKeyID)
        guard keyProvider.lookup(keyID: PeopleStore.currentKeyID) == .absent else {
          throw VoiceDataError.keyStillPresent
        }
        try removeFolder()
      default:
        break
      }
      return nil
    }

    private func removeFolder() throws {
      closePeople()
      do { try FileManager.default.removeItem(at: directory) } catch let error as CocoaError
        where error.code == .fileNoSuchFile
      {}
      guard !FileManager.default.fileExists(atPath: directory.path) else {
        throw VoiceDataError.folderRemains
      }
    }

    private func cleanHistory(of person: UUID, removeNames: Bool) throws {
      var names: [UUID: String] = [:]
      if !removeNames, let record = try existingPeople()?.person(id: person) {
        names[person] = record.displayName
      }
      try history.removeAutoAndRejects(person: person)
      try history.unlinkManualAssignments(person: person, names: names)
      guard try history.assignmentRows(person: person) == 0 else {
        throw VoiceDataError.linksRemain
      }
    }

    private func cleanAllHistory(removeNames: Bool) throws {
      var names: [UUID: String] = [:]
      if !removeNames {
        do {
          for record in try existingPeople()?.people() ?? [] {
            names[record.id] = record.displayName
          }
        } catch PeopleStoreError.corrupt {
        }
      }
      try history.removeAutoAndRejects(person: nil)
      try history.unlinkManualAssignments(person: nil, names: names)
      guard try history.assignmentRows() == 0 else { throw VoiceDataError.linksRemain }
    }
  }
#endif
