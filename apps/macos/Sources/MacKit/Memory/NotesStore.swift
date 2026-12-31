import Foundation

/// A short working-memory note attached to one app.
public struct WorkingNote: Codable, Equatable, Sendable {
    public var app: String
    public var note: String
    public var updatedAt: Date
    /// When the note stops being offered. `nil` means it never expires.
    public var expiresAt: Date?

    public init(app: String, note: String, updatedAt: Date = Date(), expiresAt: Date? = nil) {
        self.app = app
        self.note = note
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= date
    }
}

public enum NotesError: Error, Equatable, Sendable {
    case invalidApp
    case ioFailed
}

/// Small persisted working memory: at most 100 per-app notes of 500
/// characters each, stored atomically in `notes.json` under
/// `~/Library/Application Support/Mac`.
///
/// Notes are for context such as "draft reply is open", not for secrets.
/// Callers must never pass passwords or keys; as a safety net obvious
/// credential assignments and key-shaped tokens are redacted before saving.
/// Retrieval by the model is gated by `retrievalEnabled` and notes expire
/// after `expiryDays` (30 by default; 0 keeps them until deleted).
@MainActor
public final class NotesStore {
    public nonisolated static let maxNotes = 100
    public nonisolated static let maxNoteLength = 500
    public nonisolated static let maxAppLength = 128
    public nonisolated static let fileName = "notes.json"
    public nonisolated static let defaultExpiryDays = 30
    public nonisolated static let maxExpiryDays = 3650
    public nonisolated static let retrievalEnabledDefaultsKey = "mac.notes.retrieveEnabled"
    public nonisolated static let expiryDaysDefaultsKey = "mac.notes.expiryDays"

    public static let shared = NotesStore()

    public nonisolated static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return base.appendingPathComponent("Mac", isDirectory: true)
    }()

    public let directory: URL
    private let clock: () -> Date
    private let defaults: UserDefaults?
    private var inMemoryRetrievalEnabled = true
    private var inMemoryExpiryDays = defaultExpiryDays

    public init() {
        self.directory = Self.defaultDirectory
        self.clock = Date.init
        self.defaults = .standard
    }

    public init(
        directory: URL,
        clock: @escaping () -> Date = Date.init,
        defaults: UserDefaults? = nil
    ) {
        self.directory = directory
        self.clock = clock
        self.defaults = defaults
    }

    private var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    // MARK: - Settings

    /// Whether saved notes may be offered to the model for the frontmost app.
    /// Defaults to on because saving a note is already an explicit user edit.
    public var retrievalEnabled: Bool {
        get {
            guard let defaults else { return inMemoryRetrievalEnabled }
            if defaults.object(forKey: Self.retrievalEnabledDefaultsKey) == nil { return true }
            return defaults.bool(forKey: Self.retrievalEnabledDefaultsKey)
        }
        set {
            if let defaults {
                defaults.set(newValue, forKey: Self.retrievalEnabledDefaultsKey)
            } else {
                inMemoryRetrievalEnabled = newValue
            }
        }
    }

    public func setRetrievalEnabled(_ enabled: Bool) {
        retrievalEnabled = enabled
    }

    /// Days a note stays valid. `0` keeps notes until deleted.
    public var expiryDays: Int {
        get {
            guard let defaults else { return inMemoryExpiryDays }
            if defaults.object(forKey: Self.expiryDaysDefaultsKey) == nil { return Self.defaultExpiryDays }
            return Self.clampExpiryDays(defaults.integer(forKey: Self.expiryDaysDefaultsKey))
        }
        set {
            let clamped = Self.clampExpiryDays(newValue)
            if let defaults {
                defaults.set(clamped, forKey: Self.expiryDaysDefaultsKey)
            } else {
                inMemoryExpiryDays = clamped
            }
        }
    }

    /// Changes the expiry window and re-evaluates existing notes against it.
    /// Notes already expired under the previous window stay expired.
    public func setExpiryDays(_ days: Int) throws {
        let oldDays = expiryDays
        let clamped = Self.clampExpiryDays(days)
        let now = Self.wholeSecond(clock())
        let stored = readStored()
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            expiryDays = clamped
            return
        }
        let liveUnderOld = stored.filter { note in
            let oldExpiry = note.expiresAt ?? Self.expiryDate(updatedAt: note.updatedAt, days: oldDays)
            guard let oldExpiry else { return true }
            return oldExpiry > now
        }
        let updated = liveUnderOld.map { note -> WorkingNote in
            var copy = note
            copy.expiresAt = Self.expiryDate(updatedAt: copy.updatedAt, days: clamped)
            return copy
        }.filter { !$0.isExpired(at: now) }
        try persist(updated)
        expiryDays = clamped
    }

    static func clampExpiryDays(_ days: Int) -> Int {
        min(max(0, days), maxExpiryDays)
    }

    // MARK: - API

    /// The note for `app`, matched case-insensitively. Expired notes are skipped.
    public func note(for app: String) -> String? {
        guard let wanted = Self.normalizedApp(app) else { return nil }
        return load().first(where: {
            $0.app.caseInsensitiveCompare(wanted) == .orderedSame
        })?.note
    }

    /// The live note for `app` when retrieval is enabled, used by `notes_get`.
    public func retrievableNote(for app: String) -> WorkingNote? {
        guard retrievalEnabled else { return nil }
        guard let wanted = Self.normalizedApp(app) else { return nil }
        return load().first(where: {
            $0.app.caseInsensitiveCompare(wanted) == .orderedSame
        })
    }

    /// Saves (or replaces) the note for `app`. A blank note removes the
    /// entry. Notes longer than 500 characters are truncated. A nil
    /// `expiresAt` uses the configured expiry window.
    public func setNote(app: String, note: String, expiresAt: Date? = nil) throws {
        guard let normalizedApp = Self.normalizedApp(app) else {
            throw NotesError.invalidApp
        }
        var notes = load()
        let before = notes.count
        notes.removeAll { $0.app.caseInsensitiveCompare(normalizedApp) == .orderedSame }
        let cleaned = Self.prepareNote(note)
        let now = Self.wholeSecond(clock())
        if cleaned.isEmpty {
            if notes.count != before {
                try save(notes)
            }
            return
        }
        let expiry: Date?
        if let expiresAt {
            expiry = Self.wholeSecond(expiresAt)
        } else {
            expiry = Self.expiryDate(updatedAt: now, days: expiryDays)
        }
        if let expiry, expiry <= now {
            if notes.count != before {
                try save(notes)
            }
            return
        }
        notes.append(WorkingNote(app: normalizedApp, note: cleaned, updatedAt: now, expiresAt: expiry))
        if notes.count > Self.maxNotes {
            // Evict the least recently updated notes, oldest first.
            notes.sort { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                return lhs.app.lowercased() < rhs.app.lowercased()
            }
            notes.removeFirst(notes.count - Self.maxNotes)
        }
        try save(notes)
    }

    /// Removes the note for `app`, matched case-insensitively. Failures are
    /// ignored so removal is always safe to call.
    public func remove(app: String) {
        guard let wanted = Self.normalizedApp(app) else { return }
        var notes = load()
        let before = notes.count
        notes.removeAll { $0.app.caseInsensitiveCompare(wanted) == .orderedSame }
        if notes.count != before {
            try? save(notes)
        }
    }

    /// All live notes, most recently updated first.
    public func all() -> [WorkingNote] {
        load().sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            let left = lhs.app.lowercased()
            let right = rhs.app.lowercased()
            if left != right { return left < right }
            return lhs.app < rhs.app
        }
    }

    /// Notes whose app or text contains every whitespace-separated token of
    /// `query`, case-insensitively. A blank query returns all live notes.
    public func search(_ query: String) -> [WorkingNote] {
        let tokens = query.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        let live = all()
        guard !tokens.isEmpty else { return live }
        return live.filter { note in
            let haystack = (note.app + "\n" + note.note).lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
    }

    /// Drops expired notes and writes the result. Returns how many were removed.
    @discardableResult
    public func purgeExpired() -> Int {
        let now = Self.wholeSecond(clock())
        let stored = readStored()
        let live = stored.map { note -> WorkingNote in
            var copy = note
            if copy.expiresAt == nil {
                copy.expiresAt = Self.expiryDate(updatedAt: copy.updatedAt, days: expiryDays)
            }
            return copy
        }.filter { !$0.isExpired(at: now) }
        let removed = stored.count - live.count
        guard removed > 0 else { return 0 }
        try? persist(live)
        return removed
    }

    /// Removes every saved note.
    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Validation and redaction

    nonisolated static func normalizedApp(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxAppLength else { return nil }
        return trimmed
    }

    /// Best-effort cleaning: redact obvious credentials, trim outer
    /// whitespace and cap at 500 characters.
    static func prepareNote(_ raw: String) -> String {
        let redacted = redactSecrets(raw)
        let trimmed = redacted.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxNoteLength {
            return trimmed
        }
        return String(trimmed.prefix(maxNoteLength))
    }

    /// Redacts labelled credential assignments (`password: ...`,
    /// `token=...`) and common key-shaped tokens. This is a safety net only;
    /// callers remain responsible for keeping secrets out of notes.
    public static func redactSecrets(_ text: String) -> String {
        var result = text
        let rules: [(pattern: String, template: String)] = [
            (
                #"(?i)\b(password|passcode|secret|token|api[ _-]?key|access[ _-]?key|private[ _-]?key)\b(\s*[:=]\s*)(\S+)"#,
                "$1$2[redacted]"
            ),
            (
                #"\b(sk-[A-Za-z0-9_-]{12,}|ghp_[A-Za-z0-9]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{12,})\b"#,
                "[redacted]"
            ),
        ]
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: rule.template
            )
        }
        return result
    }

    // MARK: - Persistence

    static func expiryDate(updatedAt: Date, days: Int) -> Date? {
        guard days > 0 else { return nil }
        return wholeSecond(updatedAt.addingTimeInterval(Double(days) * 86_400))
    }

    /// Normalizes the stored file (dedupe, bounds) without applying expiry.
    private func readStored() -> [WorkingNote] {
        guard let data = try? Data(contentsOf: fileURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let raw = try? decoder.decode([WorkingNote].self, from: data) else {
            return []
        }
        var byKey: [String: WorkingNote] = [:]
        for var note in raw {
            guard let app = Self.normalizedApp(note.app) else { continue }
            note.app = app
            note.note = Self.prepareNote(note.note)
            guard !note.note.isEmpty else { continue }
            note.updatedAt = Self.wholeSecond(note.updatedAt)
            if let expiry = note.expiresAt {
                note.expiresAt = Self.wholeSecond(expiry)
            }
            let key = app.lowercased()
            if let existing = byKey[key] {
                if note.updatedAt >= existing.updatedAt {
                    byKey[key] = note
                }
            } else {
                byKey[key] = note
            }
        }
        let notes = Array(byKey.values)
        guard notes.count > Self.maxNotes else { return notes }
        return Array(notes.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.app.lowercased() < rhs.app.lowercased()
        }.prefix(Self.maxNotes))
    }

    /// Live notes: legacy notes without `expiresAt` adopt the current window,
    /// expired notes are dropped and the pruned set is written back.
    private func load() -> [WorkingNote] {
        let stored = readStored()
        let now = Self.wholeSecond(clock())
        var changed = false
        var live: [WorkingNote] = []
        for var note in stored {
            if note.expiresAt == nil, expiryDays > 0 {
                note.expiresAt = Self.expiryDate(updatedAt: note.updatedAt, days: expiryDays)
                changed = true
            }
            if note.isExpired(at: now) {
                changed = true
                continue
            }
            live.append(note)
        }
        if changed, live.count != stored.count {
            try? persist(live)
        }
        return live
    }

    private func save(_ notes: [WorkingNote]) throws {
        let now = Self.wholeSecond(clock())
        let live = notes.filter { !$0.isExpired(at: now) }
        try persist(live)
    }

    private func persist(_ notes: [WorkingNote]) throws {
        let sorted = notes.sorted { lhs, rhs in
            let left = lhs.app.lowercased()
            let right = rhs.app.lowercased()
            if left != right { return left < right }
            return lhs.app < rhs.app
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(sorted)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            throw NotesError.ioFailed
        }
    }

    /// JSON ISO8601 dates have one-second resolution; truncate so values
    /// read back equal what was written.
    static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
