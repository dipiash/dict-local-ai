import CryptoKit
import DictStorage
import Foundation

struct AESGCMVoiceSampleSealer: VoiceSampleSealer {
  struct InvalidInput: Error {}

  func seal(_ plaintext: Data, key: Data, aad: Data) throws -> (nonce: Data, ciphertext: Data) {
    guard key.count == 32 else { throw InvalidInput() }
    let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), authenticating: aad)
    return (Data(box.nonce), box.ciphertext + box.tag)
  }

  func open(nonce: Data, ciphertext: Data, key: Data, aad: Data) throws -> Data {
    guard key.count == 32, ciphertext.count >= 16 else { throw InvalidInput() }
    let box = try AES.GCM.SealedBox(
      nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext.dropLast(16),
      tag: ciphertext.suffix(16))
    return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
  }
}
