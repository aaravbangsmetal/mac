import Foundation

/// A short working-memory note attached to one app.
public struct WorkingNote: Codable, Equatable, Sendable {
    public var app: String
    public var note: String
    public var updatedAt: Date

    public init(app: String, note: String, updatedAt: Date = Date()) {
        self.app = app
        self.note = note
        self.updatedAt = updatedAt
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
@MainActor
public final class NotesStore {
    public static let maxNotes = 100
    public static let maxNoteLength = 500
    public static let maxAppLength = 128
    public static let fileName = "notes.json"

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

    public init() {
        self.directory = Self.defaultDirectory
        self.clock = Date.init
    }

    public init(directory: URL, clock: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.clock = clock
    }

    private var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    // MARK: - API

    /// The note for `app`, matched case-insensitively.
    public func note(for app: String) -> String? {
        guard let wanted = Self.normalizedApp(app) else { return nil }
        return load().first(where: {
            $0.app.caseInsensitiveCompare(wanted) == .orderedSame
        })?.note
    }

    /// Saves (or replaces) the note for `app`. A blank note removes the
    /// entry. Notes longer than 500 characters are truncated.
    public func setNote(app: String, note: String) throws {
        guard let normalizedApp = Self.normalizedApp(app) else {
            throw NotesError.invalidApp
        }
        var notes = load()
        let before = notes.count
        notes.removeAll { $0.app.caseInsensitiveCompare(normalizedApp) == .orderedSame }
        let cleaned = Self.prepareNote(note)
        if cleaned.isEmpty {
            if notes.count != before {
                try save(notes)
            }
            return
        }
        let stamp = Self.wholeSecond(clock())
        notes.append(WorkingNote(app: normalizedApp, note: cleaned, updatedAt: stamp))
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

    /// All notes, most recently updated first.
    public func all() -> [WorkingNote] {
        load().sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            let left = lhs.app.lowercased()
            let right = rhs.app.lowercased()
            if left != right { return left < right }
            return lhs.app < rhs.app
        }
    }

    // MARK: - Validation and redaction

    static func normalizedApp(_ raw: String) -> String? {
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

    private func load() -> [WorkingNote] {
        guard let data = try? Data(contentsOf: fileURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let raw = try? decoder.decode([WorkingNote].self, from: data) else {
            return []
        }
        // Keep loaded data inside the same bounds as setNote, deduplicating
        // case-insensitively and keeping the newest version of each app.
        var byKey: [String: WorkingNote] = [:]
        for var note in raw {
            guard let app = Self.normalizedApp(note.app) else { continue }
            note.app = app
            note.note = Self.prepareNote(note.note)
            guard !note.note.isEmpty else { continue }
            note.updatedAt = Self.wholeSecond(note.updatedAt)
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

    private func save(_ notes: [WorkingNote]) throws {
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
