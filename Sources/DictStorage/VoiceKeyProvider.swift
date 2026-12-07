import Foundation

public enum VoiceKeyLookup: Equatable, Sendable {
  case found(Data)
  case absent
  case denied
  case unavailable
}

public enum VoiceKeyError: Error, Equatable, Sendable {
  case denied, unavailable, alreadyExists
}

public protocol VoiceKeyProvider: Sendable {
  func lookup(keyID: String) -> VoiceKeyLookup
  func create(keyID: String) throws -> Data
  func delete(keyID: String) throws
}

public enum VoiceKeyScope {
  public static let productionService = "Dict Local AI voice key"

  public static func service(dataDirectory: URL, productionDirectory: URL) -> String {
    let current = dataDirectory.resolvingSymlinksInPath().standardizedFileURL.path
    let production = productionDirectory.resolvingSymlinksInPath().standardizedFileURL.path
    guard current != production else { return productionService }
    var value: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in current.utf8 {
      value ^= UInt64(byte)
      value = value &* 0x0000_0100_0000_01B3
    }
    return productionService + " " + String(format: "%016llx", value)
  }
}

public final class InMemoryVoiceKeyProvider: VoiceKeyProvider, @unchecked Sendable {
  private let lock = NSLock()
  private var keys: [String: Data] = [:]
  private var forced: VoiceKeyLookup?
  private(set) public var createCount = 0

  public init() {}

  public func force(_ condition: VoiceKeyLookup?) {
    lock.lock()
    defer { lock.unlock() }
    forced = condition
  }

  public func lookup(keyID: String) -> VoiceKeyLookup {
    lock.lock()
    defer { lock.unlock() }
    if let forced { return forced }
    return keys[keyID].map(VoiceKeyLookup.found) ?? .absent
  }

  public func create(keyID: String) throws -> Data {
    lock.lock()
    defer { lock.unlock() }
    switch forced {
    case .denied: throw VoiceKeyError.denied
    case .unavailable: throw VoiceKeyError.unavailable
    default: break
    }
    guard keys[keyID] == nil else { throw VoiceKeyError.alreadyExists }
    let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    keys[keyID] = key
    createCount += 1
    return key
  }

  public func delete(keyID: String) throws {
    lock.lock()
    defer { lock.unlock() }
    switch forced {
    case .denied: throw VoiceKeyError.denied
    case .unavailable: throw VoiceKeyError.unavailable
    default: keys[keyID] = nil
    }
  }

  public func alias(_ keyID: String, of existing: String) {
    lock.lock()
    defer { lock.unlock() }
    keys[keyID] = keys[existing]
  }

  public func hasKey(_ keyID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return keys[keyID] != nil
  }
}
