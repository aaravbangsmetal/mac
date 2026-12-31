import Foundation

/// Thread-safe box for the `UserDefaults` suite used by screen memory settings.
///
/// `UserDefaults` documents itself as thread-safe, but it is not `Sendable`, so the
/// async manager passes this wrapper across isolation boundaries instead.
public struct ScreenMemoryDefaults: @unchecked Sendable {
    private let storage: UserDefaults

    public init(_ defaults: UserDefaults) {
        self.storage = defaults
    }

    public func object(forKey key: String) -> Any? {
        storage.object(forKey: key)
    }

    public func bool(forKey key: String) -> Bool {
        storage.bool(forKey: key)
    }

    public func integer(forKey key: String) -> Int {
        storage.integer(forKey: key)
    }

    public func set(_ value: Any?, forKey key: String) {
        storage.set(value, forKey: key)
    }
}

/// Fixed size limits for stored screen-memory excerpts.
///
/// These limits are deliberately small: screen memory stores short text excerpts,
/// never screenshots, images or full window trees.
public enum ScreenMemoryLimits {
    /// Maximum UTF-8 bytes kept for the text excerpt of one entry.
    public static let maxTextBytes = 2048
    /// Maximum characters kept for an app name or window title.
    public static let maxLabelCharacters = 200
    /// Default retention in minutes (one hour).
    public static let defaultRetentionMinutes = 60
    /// Default maximum number of entries.
    public static let defaultMaxEntries = 500
    /// Upper bound accepted for `maxEntries`.
    public static let hardMaxEntries = 10_000
    /// Largest plaintext input accepted by `record` before redaction, in UTF-8 bytes.
    public static let maxInputTextBytes = 1_048_576
    /// Largest encrypted store file accepted on load, in bytes.
    public static let maxEncryptedFileBytes = 64 * 1024 * 1024

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes without splitting a character.
    public static func truncateUTF8(_ text: String, to maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var result = ""
        var used = 0
        for character in text {
            let size = character.utf8.count
            if used + size > maxBytes { break }
            result.append(character)
            used += size
        }
        return result
    }
}

/// One remembered excerpt of what was on screen.
///
/// `text` is a redacted, truncated text excerpt. Sensitive entries are never stored.
public struct ScreenMemoryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var timestamp: Date
    public var app: String
    public var windowTitle: String
    public var text: String
    public var isSensitive: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        app: String,
        windowTitle: String,
        text: String,
        isSensitive: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.app = app
        self.windowTitle = windowTitle
        self.text = text
        self.isSensitive = isSensitive
    }
}

/// User settings for local screen memory.
///
/// Screen memory is opt-in: `enabled` defaults to `false`.
/// `retentionMinutes` is one of 15, 60, 480 or 0 ("until cleared").
public struct ScreenMemorySettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var retentionMinutes: Int
    public var maxEntries: Int

    public init(
        enabled: Bool = false,
        retentionMinutes: Int = ScreenMemoryLimits.defaultRetentionMinutes,
        maxEntries: Int = ScreenMemoryLimits.defaultMaxEntries
    ) {
        self.enabled = enabled
        self.retentionMinutes = retentionMinutes
        self.maxEntries = maxEntries
    }
}

/// Errors thrown by screen-memory operations. They never carry screen text or keys.
public enum ScreenMemoryError: Error, Equatable, Sendable {
    /// The user has not opted in (or has turned screen memory off).
    case disabled
    /// The entry was flagged as sensitive (secure fields, password entry, and so on).
    case sensitiveContent
    /// The excerpt was blank after sanitizing.
    case emptyContent
    /// The input or store exceeded a hard size bound.
    case tooLarge
    /// Encryption, decryption or authentication failed (including tampering).
    case cryptoFailed
    /// Reading or writing the local store failed.
    case ioFailed
    /// The encryption key could not be loaded from the Keychain or key provider.
    case keyUnavailable
}
