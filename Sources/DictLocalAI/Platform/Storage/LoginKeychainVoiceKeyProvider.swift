import DictStorage
import Foundation
import Security

struct LoginKeychainVoiceKeyProvider: VoiceKeyProvider {
  let service: String
  private let keychain: SecurityToolKeychain

  init(service: String, keychain: SecurityToolKeychain = SecurityToolKeychain()) {
    self.service = service
    self.keychain = keychain
  }

  static func lookup(status: SecurityToolKeychain.Status, secret: String?) -> VoiceKeyLookup {
    switch status {
    case .ok: return secret.flatMap(decode).map(VoiceKeyLookup.found) ?? .unavailable
    case .notFound: return .absent
    case .denied: return .denied
    case .duplicate, .unavailable: return .unavailable
    }
  }

  static func error(status: SecurityToolKeychain.Status) -> VoiceKeyError {
    switch status {
    case .duplicate: return .alreadyExists
    case .denied: return .denied
    case .ok, .notFound, .unavailable: return .unavailable
    }
  }

  static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

  static func decode(_ text: String) -> Data? {
    guard text.count == 64 else { return nil }
    var bytes: [UInt8] = []
    var index = text.startIndex
    while index < text.endIndex {
      let next = text.index(index, offsetBy: 2)
      guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
      bytes.append(byte)
      index = next
    }
    return Data(bytes)
  }

  func lookup(keyID: String) -> VoiceKeyLookup {
    let (status, secret) = keychain.read(service: service, account: keyID)
    return Self.lookup(status: status, secret: secret)
  }

  func create(keyID: String) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw VoiceKeyError.unavailable
    }
    let key = Data(bytes)
    let status = keychain.add(service: service, account: keyID, secret: Self.hex(key))
    guard status == .ok else { throw Self.error(status: status) }
    return key
  }

  func delete(keyID: String) throws {
    let status = keychain.delete(service: service, account: keyID)
    guard status == .ok else { throw Self.error(status: status) }
  }
}
