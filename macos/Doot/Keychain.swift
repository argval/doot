import Foundation
import Security

/// Keeps the Doot sign-in (account `doot`) in the user's login Keychain, outside preferences and logs.
/// Older builds stored provider keys here; they stay untouched.
enum Keychain {
  private static func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "dev.doot.phase2.providers",
      kSecAttrAccount as String: account,
    ]
  }

  static func read(_ account: String) throws -> String {
    var request = query(account)
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &result)
    if status == errSecItemNotFound { return "" }
    guard status == errSecSuccess, let data = result as? Data,
      let value = String(data: data, encoding: .utf8)
    else { throw failure(status) }
    return value
  }

  static func save(_ value: String, account: String) throws {
    let request = query(account)
    if value.isEmpty {
      let status = SecItemDelete(request as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
      return
    }
    let attributes = [kSecValueData as String: Data(value.utf8)]
    var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(request.merging(attributes) { _, new in new } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw failure(status) }
  }

  private static func failure(_ status: OSStatus) -> SessionError {
    .failed("Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? String(status))")
  }
}
