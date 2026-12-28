import Foundation
import Security

/// The only place secrets are kept: the ChatGPT tokens and the OpenAI API key. Items are
/// readable after the first unlock (so a background intent can use them while the phone is
/// locked) and never leave this device. No access group: only this app reads them.
enum DotKeychain {
    private static let service = Bundle.main.bundleIdentifier ?? "DotPhone"

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    /// `missing` is certain (nothing is stored). `locked` is temporary: the Keychain cannot be
    /// read right now (before the first unlock after a restart, or any other read failure), so
    /// nothing may be concluded from it and nothing may be deleted because of it.
    enum Presence: String { case present, missing, locked }

    /// The value together with why there is none.
    static func load(_ account: String) -> (data: Data?, presence: Presence) {
        var q = query(account)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data { return (data, .present) }
        return (nil, status == errSecItemNotFound ? .missing : .locked)
    }

    static func read(_ account: String) -> Data? { load(account).data }

    /// Replaces the value in place (never delete-then-add: a process killed in between would
    /// lose a refresh token that cannot be had again). Returns the Keychain's status code.
    @discardableResult
    static func write(_ account: String, _ data: Data) -> OSStatus {
        let values: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        return SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil)
    }

    @discardableResult
    static func delete(_ account: String) -> OSStatus {
        SecItemDelete(query(account) as CFDictionary)
    }
}
