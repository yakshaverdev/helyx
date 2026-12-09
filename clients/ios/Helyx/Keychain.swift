import Foundation
import Security

/// The secrets of the app in the Keychain: the token of a local server and
/// the state of each pairing, one generic-password item of this app for each
/// account, readable after the first unlock and on this device only
/// (`docs/features/ios-app.md`, "Ownership"). The service is the bundle
/// identifier, so a product that changes its identifier keeps its own item.
enum Keychain {
    private static var service: String {
        Bundle.main.bundleIdentifier ?? "dev.helyx.app"
    }

    private static func item(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load(account: String = "token") -> Data? {
        var query = item(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess else {
            return nil
        }
        return found as? Data
    }

    /// False when the Keychain refused the item, as it does for an app with
    /// no signature.
    static func save(_ data: Data, account: String = "token") -> Bool {
        let key = item(account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var added = key
        added.merge(attributes) { _, new in new }
        return SecItemAdd(added as CFDictionary, nil) == errSecSuccess
    }
}
