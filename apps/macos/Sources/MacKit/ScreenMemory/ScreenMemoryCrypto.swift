import CryptoKit
import Foundation
import Security

/// Supplies the symmetric key that encrypts the local screen-memory file.
///
/// The production provider keeps the key in the Keychain. Tests use an in-memory provider.
public protocol ScreenMemoryKeyProviding {
    /// Returns the existing key, creating one on first use when the provider supports it.
    func loadKey() throws -> SymmetricKey
    /// Replaces the stored key.
    func storeKey(_ key: SymmetricKey) throws
    /// Removes the stored key.
    func deleteKey() throws
}

/// Keychain-backed key provider for screen memory.
///
/// Stores a 32-byte AES-256 key as a generic password with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so it never leaves this Mac
/// and is available after the first unlock following a reboot.
public struct KeychainScreenMemoryKeyProvider: ScreenMemoryKeyProviding, Sendable {
    public static let defaultService = "io.github.aaravbangsmetal.mac.screen-memory"
    public static let defaultAccount = "memory-key"
    private static let keyByteCount = 32

    public let service: String
    public let account: String

    public init(
        service: String = KeychainScreenMemoryKeyProvider.defaultService,
        account: String = KeychainScreenMemoryKeyProvider.defaultAccount
    ) {
        self.service = service
        self.account = account
    }

    public func loadKey() throws -> SymmetricKey {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count == Self.keyByteCount else {
                throw ScreenMemoryError.keyUnavailable
            }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            let created = SymmetricKey(size: .bits256)
            try storeKey(created)
            return created
        default:
            throw ScreenMemoryError.keyUnavailable
        }
    }

    public func storeKey(_ key: SymmetricKey) throws {
        let data = key.withUnsafeBytes { Data($0) }
        guard data.count == Self.keyByteCount else {
            throw ScreenMemoryError.keyUnavailable
        }

        var addQuery = baseQuery()
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        switch addStatus {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            let query = baseQuery()
            let updates: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw ScreenMemoryError.keyUnavailable
            }
        default:
            throw ScreenMemoryError.keyUnavailable
        }
    }

    public func deleteKey() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ScreenMemoryError.keyUnavailable
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// In-memory key provider for checks and tests. Never touches the real Keychain.
public final class FakeScreenMemoryKeyProvider: ScreenMemoryKeyProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var unavailable = false

    public init(key: SymmetricKey? = nil) {
        self.key = key
    }

    /// When true, every operation throws `.keyUnavailable`, simulating a denied Keychain.
    public var simulateUnavailable: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return unavailable
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            unavailable = newValue
        }
    }

    /// True when a key is currently held in memory.
    public var hasKey: Bool {
        lock.lock()
        defer { lock.unlock() }
        return key != nil
    }

    public func loadKey() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if unavailable { throw ScreenMemoryError.keyUnavailable }
        if let key { return key }
        let created = SymmetricKey(size: .bits256)
        key = created
        return created
    }

    public func storeKey(_ key: SymmetricKey) throws {
        lock.lock()
        defer { lock.unlock() }
        if unavailable { throw ScreenMemoryError.keyUnavailable }
        self.key = key
    }

    public func deleteKey() throws {
        lock.lock()
        defer { lock.unlock() }
        if unavailable { throw ScreenMemoryError.keyUnavailable }
        key = nil
    }
}

/// Authenticated encryption for the local screen-memory store.
///
/// Envelope layout (version 1): `version byte (0x01) || nonce (12 bytes) || ciphertext || tag (16 bytes)`.
/// The nonce is random for every seal. Any modification fails authentication.
public enum ScreenMemoryCrypto {
    public static let envelopeVersion: UInt8 = 1
    private static let nonceByteCount = 12
    private static let tagByteCount = 16
    private static let minimumEnvelopeBytes = 1 + nonceByteCount + tagByteCount

    public static func seal(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        do {
            let nonce = AES.GCM.Nonce()
            let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
            guard let combined = box.combined else {
                throw ScreenMemoryError.cryptoFailed
            }
            var envelope = Data(capacity: 1 + combined.count)
            envelope.append(envelopeVersion)
            envelope.append(combined)
            return envelope
        } catch let error as ScreenMemoryError {
            throw error
        } catch {
            throw ScreenMemoryError.cryptoFailed
        }
    }

    public static func open(_ sealed: Data, key: SymmetricKey) throws -> Data {
        guard sealed.count >= minimumEnvelopeBytes else {
            throw ScreenMemoryError.cryptoFailed
        }
        guard sealed[sealed.startIndex] == envelopeVersion else {
            throw ScreenMemoryError.cryptoFailed
        }
        let combined = Data(sealed.dropFirst())
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw ScreenMemoryError.cryptoFailed
        }
    }
}
