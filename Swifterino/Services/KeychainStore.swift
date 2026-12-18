import Foundation
import Security

/// Tiny wrapper around Keychain Services for storing the OAuth token.
/// Kept dependency-free on purpose — no third-party keychain wrapper needed for one string.
enum KeychainStore {
    /// Naming the account as well as the service makes this one credential
    /// unambiguous in Keychain and avoids broad delete/re-add operations.
    private static let account = "twitch-oauth-token"

    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` keeps the OAuth
    /// token available after a normal app relaunch, but prevents it from
    /// being included in device backups or transferred to another Mac.
    @discardableResult
    static func save(_ value: String, service: String) -> Bool {
        let data = Data(value.utf8)
        let query = itemQuery(service: service)
        let update: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return true
        }
        // Another app lifecycle event may have created the same item between
        // the update and add; retry as an update instead of discarding it.
        return addStatus == errSecDuplicateItem &&
            SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecSuccess
    }

    static func load(service: String) -> String? {
        if let value = read(query: itemQuery(service: service)) {
            return value
        }

        // Migrate the early builds' service-only record on first launch.
        // This lets people keep their existing session after upgrading.
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        guard let legacyValue = read(query: legacyQuery), save(legacyValue, service: service) else {
            return nil
        }
        // Keep the old record here: its broad query would also match the new
        // account-scoped item. It is ignored after this point and sign-out
        // removes both records.
        return legacyValue
    }

    static func delete(service: String) {
        SecItemDelete(itemQuery(service: service) as CFDictionary)
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(legacyQuery as CFDictionary)
    }

    private static func itemQuery(service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private static func read(query: [String: Any]) -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
