import CryptoKit
import Foundation
import LocalAuthentication
import Security

let service = "Dict Local AI voice key probe"
let account = "probe"
let build = "BUILD_TAG"
let args = CommandLine.arguments.dropFirst()
let command = args.first ?? "read"
let dataProtection = args.contains("--dp")

func base() -> [String: Any] {
  var query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
  ]
  if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
  return query
}

func state(_ status: OSStatus) -> String {
  switch status {
  case errSecSuccess: "found"
  case errSecItemNotFound: "absent"
  case errSecInteractionNotAllowed: "unavailable"
  case errSecAuthFailed, errSecUserCanceled: "denied"
  case errSecMissingEntitlement: "missing-entitlement"
  case errSecDuplicateItem: "already-exists"
  default: "other"
  }
}

func report(_ status: OSStatus, _ data: Data? = nil) {
  let message = (SecCopyErrorMessageString(status, nil) as String?) ?? ""
  var line =
    "build=\(build) variant=\(dataProtection ? "data-protection" : "login") command=\(command) status=\(status) state=\(state(status)) message=\"\(message)\""
  if let data {
    line +=
      " key-sha256="
      + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(12)
  }
  print(line)
}

let securityTool = SecurityToolKeychain()
let secService = "Dict Local AI voice key probe sec"

func reportSecurity(_ status: SecurityToolKeychain.Status, _ secret: String? = nil) {
  var line = "build=\(build) variant=security-tool command=\(command) state=\(status)"
  if let secret {
    line +=
      " key-sha256="
      + SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12)
  }
  print(line)
}

switch command {
case "sec-create":
  var bytes = [UInt8](repeating: 0, count: 32)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { exit(2) }
  let secret = bytes.map { String(format: "%02x", $0) }.joined()
  reportSecurity(securityTool.add(service: secService, account: account, secret: secret), secret)
case "sec-read":
  let (status, secret) = securityTool.read(service: secService, account: account)
  reportSecurity(status, secret)
case "sec-delete":
  reportSecurity(securityTool.delete(service: secService, account: account))
case "create":
  var bytes = [UInt8](repeating: 0, count: 32)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { exit(2) }
  var query = base()
  query[kSecValueData as String] = Data(bytes)
  query[kSecAttrSynchronizable as String] = false
  if dataProtection {
    query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
  }
  report(SecItemAdd(query as CFDictionary, nil), Data(bytes))
case "read", "read-ui":
  var query = base()
  query[kSecReturnData as String] = true
  if command == "read" {
    let context = LAContext()
    context.interactionNotAllowed = true
    SecKeychainSetUserInteractionAllowed(false)
    query[kSecUseAuthenticationContext as String] = context
  }
  var result: CFTypeRef?
  let status = SecItemCopyMatching(query as CFDictionary, &result)
  report(status, result as? Data)
case "delete":
  report(SecItemDelete(base() as CFDictionary))
case "sync-count":
  var query = base()
  query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
  query[kSecMatchLimit as String] = kSecMatchLimitAll
  query[kSecReturnAttributes as String] = true
  var result: CFTypeRef?
  let status = SecItemCopyMatching(query as CFDictionary, &result)
  let items = (result as? [[String: Any]]) ?? []
  let synced = items.filter { ($0[kSecAttrSynchronizable as String] as? Bool) == true }.count
  report(status)
  print("records=\(items.count) synchronizable=\(synced)")
default:
  print("unknown command \(command)")
  exit(64)
}
