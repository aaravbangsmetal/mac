import CryptoKit
import Foundation

private struct StoredMemoryPayload: Codable {
    var version: Int
    var entries: [ScreenMemoryEntry]
}

/// Encrypted, expiring, local-only store of screen text excerpts.
///
/// Opt-in: `isEnabled` defaults to `false`. Nothing is written until the user enables
/// memory and records an entry. Entries are redacted, capped, encrypted with AES-GCM
/// and written atomically to `memory.enc` with `0600` permissions.
///
/// The store never logs content, titles, keys or errors. Loading is lazy; if the key
/// cannot be loaded the store throws `.keyUnavailable` and never falls back to plaintext.
// The manager owns its store exclusively so file and Keychain I/O stay off the main actor.
public final class ScreenMemoryStore {
    public nonisolated static let enabledDefaultsKey = "mac.screenMemory.enabled"
    public nonisolated static let retentionDefaultsKey = "mac.screenMemory.retentionMinutes"
    public nonisolated static let maxEntriesDefaultsKey = "mac.screenMemory.maxEntries"
    public nonisolated static let fileName = "memory.enc"

    /// Default shared directory: `~/Library/Application Support/Mac/screen-memory`.
    public nonisolated static let defaultDirectory: URL = {
        let base: URL
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            base = support
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        }
        return base
            .appendingPathComponent("Mac", isDirectory: true)
            .appendingPathComponent("screen-memory", isDirectory: true)
    }()

    public let directory: URL
    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    private let keyProvider: any ScreenMemoryKeyProviding
    private let clock: @Sendable () -> Date
    private let defaults: ScreenMemoryDefaults?

    private var inMemoryEnabled = false
    private var inMemoryRetentionMinutes = ScreenMemoryLimits.defaultRetentionMinutes
    private var inMemoryMaxEntries = ScreenMemoryLimits.defaultMaxEntries

    private var loaded = false
    private var entries: [ScreenMemoryEntry] = []
    private var cachedKey: SymmetricKey?

    /// Creates a store. Pass `defaults: nil` (the default) for an in-memory-only settings
    /// configuration, as used by checks.
    public init(
        directory: URL,
        keyProvider: any ScreenMemoryKeyProviding = KeychainScreenMemoryKeyProvider(),
        clock: @escaping @Sendable () -> Date = Date.init,
        defaults: ScreenMemoryDefaults? = nil
    ) {
        self.directory = directory
        self.keyProvider = keyProvider
        self.clock = clock
        self.defaults = defaults
        if let defaults {
            if defaults.object(forKey: Self.enabledDefaultsKey) != nil {
                inMemoryEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
            }
            if defaults.object(forKey: Self.retentionDefaultsKey) != nil {
                inMemoryRetentionMinutes = max(0, defaults.integer(forKey: Self.retentionDefaultsKey))
            }
            if defaults.object(forKey: Self.maxEntriesDefaultsKey) != nil {
                let stored = defaults.integer(forKey: Self.maxEntriesDefaultsKey)
                inMemoryMaxEntries = min(max(1, stored), ScreenMemoryLimits.hardMaxEntries)
            }
        }
    }

    /// Creates a store in the default shared directory.
    public convenience init(
        keyProvider: any ScreenMemoryKeyProviding = KeychainScreenMemoryKeyProvider(),
        clock: @escaping @Sendable () -> Date = Date.init,
        defaults: ScreenMemoryDefaults? = nil
    ) {
        self.init(
            directory: ScreenMemoryStore.defaultDirectory,
            keyProvider: keyProvider,
            clock: clock,
            defaults: defaults
        )
    }

    // MARK: - Settings

    /// Whether screen memory is enabled. Defaults to `false`.
    /// Turning this off clears stored entries (settings and key are kept).
    public var isEnabled: Bool {
        get {
            guard let defaults else { return inMemoryEnabled }
            if defaults.object(forKey: Self.enabledDefaultsKey) == nil { return false }
            return defaults.bool(forKey: Self.enabledDefaultsKey)
        }
        set { try? setEnabled(newValue) }
    }

    /// Revokes access before deletion. Re-enabling retries deletion before reopening access.
    public func setEnabled(_ enabled: Bool) throws {
        if enabled {
            guard !isEnabled else { return }
            try forgetAll()
        }
        if let defaults {
            defaults.set(enabled, forKey: Self.enabledDefaultsKey)
        } else {
            inMemoryEnabled = enabled
        }
        if !enabled {
            try forgetAll()
        }
    }

    /// Retention window in minutes. `0` keeps entries until cleared.
    public var retentionMinutes: Int {
        get {
            guard let defaults else { return inMemoryRetentionMinutes }
            if defaults.object(forKey: Self.retentionDefaultsKey) == nil {
                return ScreenMemoryLimits.defaultRetentionMinutes
            }
            return max(0, defaults.integer(forKey: Self.retentionDefaultsKey))
        }
        set {
            let clamped = max(0, newValue)
            if let defaults {
                defaults.set(clamped, forKey: Self.retentionDefaultsKey)
            } else {
                inMemoryRetentionMinutes = clamped
            }
        }
    }

    /// Maximum number of entries kept. Oldest entries are evicted first.
    public var maxEntries: Int {
        get {
            guard let defaults else { return inMemoryMaxEntries }
            if defaults.object(forKey: Self.maxEntriesDefaultsKey) == nil {
                return ScreenMemoryLimits.defaultMaxEntries
            }
            let stored = defaults.integer(forKey: Self.maxEntriesDefaultsKey)
            return min(max(1, stored), ScreenMemoryLimits.hardMaxEntries)
        }
        set {
            let clamped = min(max(1, newValue), ScreenMemoryLimits.hardMaxEntries)
            if let defaults {
                defaults.set(clamped, forKey: Self.maxEntriesDefaultsKey)
            } else {
                inMemoryMaxEntries = clamped
            }
        }
    }

    // MARK: - Public API

    /// Decrypts the store file and replaces the in-memory entries.
    ///
    /// A missing file means an empty store. A tampered or undecryptable file throws
    /// `.cryptoFailed` and leaves no entries visible.
    public func load() throws {
        guard isEnabled else { return }
        do {
            entries = try readEntriesFromDisk()
            loaded = true
        } catch {
            entries = []
            loaded = false
            throw error
        }
    }

    /// Records one excerpt.
    ///
    /// Throws `.disabled` when memory is off and `.sensitiveContent` for entries flagged
    /// sensitive (never stored). Text is redacted and capped before storage. Expired
    /// entries are dropped first, then the oldest entries are evicted to honour `maxEntries`.
    @discardableResult
    public func record(_ entry: ScreenMemoryEntry) throws -> ScreenMemoryEntry {
        guard isEnabled else { throw ScreenMemoryError.disabled }
        guard !entry.isSensitive else { throw ScreenMemoryError.sensitiveContent }
        guard entry.text.utf8.count <= ScreenMemoryLimits.maxInputTextBytes,
              entry.app.utf8.count <= ScreenMemoryLimits.maxInputTextBytes,
              entry.windowTitle.utf8.count <= ScreenMemoryLimits.maxInputTextBytes
        else {
            throw ScreenMemoryError.tooLarge
        }

        let sanitized = ScreenMemorySanitizer.entry(entry)
        guard !sanitized.text.isEmpty else { throw ScreenMemoryError.emptyContent }
        try ensureLoaded()

        let previous = entries
        let now = clock()
        let cutoff = expiryCutoff(now: now, retentionMinutes: retentionMinutes)

        if let cutoff {
            entries.removeAll { $0.timestamp < cutoff }
        }

        let shouldStore: Bool
        if let cutoff {
            shouldStore = sanitized.timestamp >= cutoff
        } else {
            shouldStore = true
        }
        if shouldStore {
            let insertionIndex = entries.firstIndex { $0.timestamp <= sanitized.timestamp } ?? entries.endIndex
            entries.insert(sanitized, at: insertionIndex)
        }
        let limit = maxEntries
        if entries.count > limit {
            entries.removeLast(entries.count - limit)
        }

        do {
            try persist()
        } catch {
            entries = previous
            throw error
        }
        return sanitized
    }

    /// Searches stored, unexpired entries.
    ///
    /// The query is lowercased and split on whitespace and punctuation. Entries containing
    /// every token are preferred (newest first); otherwise entries matching some tokens are
    /// ranked by token rarity and recency. Results are always newest first within a tier.
    public func search(_ query: String, limit: Int = 20) throws -> [ScreenMemoryEntry] {
        guard isEnabled, limit > 0 else { return [] }
        try ensureLoaded()
        let tokens = Self.tokens(from: query)
        guard !tokens.isEmpty else { return [] }

        let live = liveEntries()
        let haystacks: [(entry: ScreenMemoryEntry, haystack: String)] = live.map { entry in
            let combined = entry.app + "\n" + entry.windowTitle + "\n" + entry.text
            return (entry, combined.lowercased())
        }

        var frequencies: [String: Int] = [:]
        for token in tokens {
            var count = 0
            for item in haystacks where item.haystack.contains(token) {
                count += 1
            }
            frequencies[token] = count
        }

        var candidates: [(entry: ScreenMemoryEntry, matched: Int, score: Double)] = []
        for item in haystacks {
            var matched = 0
            var score = 0.0
            for token in tokens where item.haystack.contains(token) {
                matched += 1
                let frequency = max(frequencies[token] ?? 1, 1)
                score += 1.0 / Double(frequency)
            }
            if matched > 0 {
                candidates.append((item.entry, matched, score))
            }
        }

        let fullMatches = candidates.filter { $0.matched == tokens.count }
        let ordered: [ScreenMemoryEntry]
        if !fullMatches.isEmpty {
            ordered = fullMatches.map(\.entry).sorted { $0.timestamp > $1.timestamp }
        } else {
            ordered = candidates.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.matched != rhs.matched { return lhs.matched > rhs.matched }
                return lhs.entry.timestamp > rhs.entry.timestamp
            }.map(\.entry)
        }
        return Array(ordered.prefix(limit))
    }

    /// Returns the newest unexpired entries.
    public func recent(limit: Int = 20) throws -> [ScreenMemoryEntry] {
        guard isEnabled, limit > 0 else { return [] }
        try ensureLoaded()
        let live = liveEntries().sorted { $0.timestamp > $1.timestamp }
        return Array(live.prefix(limit))
    }

    /// Removes every stored entry and deletes the store file. Settings and the key are kept.
    public func forgetAll() throws {
        entries = []
        loaded = true
        cachedKey = nil
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            throw ScreenMemoryError.ioFailed
        }
    }

    /// Drops expired entries and persists the result. No-op when nothing expired.
    public func purgeExpired() throws {
        try purgeExpired(retentionMinutes: retentionMinutes)
    }

    /// Uses the stricter window before saving the new preference, so expired entries cannot reappear.
    func setRetentionMinutes(_ minutes: Int) throws {
        let next = max(0, minutes)
        let current = retentionMinutes
        let stricter = if current == 0 || next == 0 {
            max(current, next)
        } else {
            min(current, next)
        }
        try purgeExpired(retentionMinutes: stricter)
        retentionMinutes = next
    }

    private func purgeExpired(retentionMinutes: Int) throws {
        guard isEnabled else { return }
        try ensureLoaded()
        let cutoff = expiryCutoff(now: clock(), retentionMinutes: retentionMinutes)
        let live = entries.filter { !isExpired($0, cutoff: cutoff) }
        guard live.count != entries.count else { return }
        let previous = entries
        entries = live
        do {
            if live.isEmpty {
                try forgetAll()
            } else {
                try persist()
            }
        } catch {
            entries = previous
            throw error
        }
    }

    /// Count and timestamp range of unexpired stored entries.
    public func stats() throws -> (count: Int, oldest: Date?, newest: Date?) {
        guard isEnabled else { return (0, nil, nil) }
        try ensureLoaded()
        let live = liveEntries()
        let dates = live.map(\.timestamp)
        return (live.count, dates.min(), dates.max())
    }

    // MARK: - Private

    private func ensureLoaded() throws {
        if !loaded {
            try load()
        }
    }

    var now: Date { clock() }

    private func expiryCutoff(now: Date, retentionMinutes minutes: Int) -> Date? {
        guard minutes > 0 else { return nil }
        return now.addingTimeInterval(-Double(minutes) * 60)
    }

    private func isExpired(_ entry: ScreenMemoryEntry, cutoff: Date?) -> Bool {
        guard let cutoff else { return false }
        return entry.timestamp < cutoff
    }

    private func liveEntries() -> [ScreenMemoryEntry] {
        let cutoff = expiryCutoff(now: clock(), retentionMinutes: retentionMinutes)
        return entries.filter { !isExpired($0, cutoff: cutoff) }
    }

    private static func tokens(from query: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for piece in query.lowercased().split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }) {
            let token = String(piece)
            guard !token.isEmpty, !seen.contains(token) else { continue }
            seen.insert(token)
            result.append(token)
        }
        return result
    }

    private func loadKey() throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        do {
            let key = try keyProvider.loadKey()
            cachedKey = key
            return key
        } catch {
            throw ScreenMemoryError.keyUnavailable
        }
    }

    private func readEntriesFromDisk() throws -> [ScreenMemoryEntry] {
        let fileManager = FileManager.default
        let path = fileURL.path
        guard fileManager.fileExists(atPath: path) else { return [] }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw ScreenMemoryError.ioFailed
        }
        guard data.count <= ScreenMemoryLimits.maxEncryptedFileBytes else {
            throw ScreenMemoryError.tooLarge
        }

        let key = try loadKey()
        let plaintext = try ScreenMemoryCrypto.open(data, key: key)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let payload: StoredMemoryPayload
        do {
            payload = try decoder.decode(StoredMemoryPayload.self, from: plaintext)
        } catch {
            throw ScreenMemoryError.cryptoFailed
        }
        guard payload.version == 1 else {
            throw ScreenMemoryError.cryptoFailed
        }
        return payload.entries
    }

    private func persist() throws {
        let key = try loadKey()
        let payload = StoredMemoryPayload(version: 1, entries: entries)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970

        let plaintext: Data
        do {
            plaintext = try encoder.encode(payload)
        } catch {
            throw ScreenMemoryError.ioFailed
        }
        let sealed = try ScreenMemoryCrypto.seal(plaintext, key: key)
        guard sealed.count <= ScreenMemoryLimits.maxEncryptedFileBytes else {
            throw ScreenMemoryError.tooLarge
        }
        try writeAtomically(sealed)
    }

    private func writeAtomically(_ data: Data) throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ScreenMemoryError.ioFailed
        }
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let targetURL = fileURL
        let tempURL = directory.appendingPathComponent(".memory-\(UUID().uuidString).tmp", isDirectory: false)

        do {
            guard fileManager.createFile(
                atPath: tempURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw ScreenMemoryError.ioFailed
            }
            let handle = try FileHandle(forWritingTo: tempURL)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                try? fileManager.removeItem(at: tempURL)
                throw ScreenMemoryError.ioFailed
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            if fileManager.fileExists(atPath: targetURL.path) {
                _ = try fileManager.replaceItemAt(targetURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: targetURL)
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        } catch let error as ScreenMemoryError {
            try? fileManager.removeItem(at: tempURL)
            throw error
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw ScreenMemoryError.ioFailed
        }
    }
}
