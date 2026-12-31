import Foundation
import Security

/// Where provider API keys live. Only `KeychainSecretStore` is used by the
/// app; tests inject `FakeSecretStore` so they never touch the real Keychain or
/// trigger a system prompt.
///
/// Each provider has its own account so switching providers keeps each key.
/// Implementations must never log the value.
public protocol SecretStore: Sendable {
    /// Reads the secret stored for `account`, or `nil` when none is stored.
    func get(account: String) -> String?
    /// Stores `value` for `account`. Returns `false` when the backing store
    /// refused the write.
    @discardableResult
    func set(account: String, value: String) -> Bool
    /// Removes the secret stored for `account`. Deleting a missing secret
    /// succeeds.
    @discardableResult
    func delete(account: String) -> Bool
}

/// Generic-password Keychain items for provider API keys.
///
/// `kSecAttrAccessibleAfterFirstUnlock` lets the menu bar app read keys after
/// login without keeping them in preferences. Values are only read into memory
/// and are never logged.
public struct KeychainSecretStore: SecretStore {
    public static let service = "io.github.aaravbangsmetal.mac"

    public init() {}

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    public func set(account: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query = baseQuery(account: account) as CFDictionary
        let lookupStatus = SecItemCopyMatching(query, nil)
        if lookupStatus == errSecSuccess {
            let changes: [String: Any] = [kSecValueData as String: data]
            return SecItemUpdate(query, changes as CFDictionary) == errSecSuccess
        }
        guard lookupStatus == errSecItemNotFound else { return false }
        var addition = baseQuery(account: account)
        addition[kSecValueData as String] = data
        addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(addition as CFDictionary, nil) == errSecSuccess
    }

    public func get(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Thread-safe in-memory stand-in for the Keychain, for checks and previews.
public final class FakeSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(initial: [String: String] = [:]) {
        self.values = initial
    }

    @discardableResult
    public func set(account: String, value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        values[account] = value
        return true
    }

    public func get(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: account)
        return true
    }
}
