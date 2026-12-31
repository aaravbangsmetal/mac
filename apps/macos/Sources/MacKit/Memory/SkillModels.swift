import Foundation

/// One recorded action in a saved routine. Arguments are plain strings so a
/// skill stays portable and readable on disk; placeholders such as
/// `{{name}}` are filled in by `SkillRunner`.
public struct SkillStep: Codable, Equatable, Sendable {
    public var op: String
    public var label: String
    public var arguments: [String: String]
    public var expect: String?

    public init(op: String, label: String = "", arguments: [String: String] = [:], expect: String? = nil) {
        self.op = op
        self.label = label
        self.arguments = arguments
        self.expect = expect
    }
}

/// A saved routine: an ordered list of tool calls the user chose to keep.
/// Skills go through the same engine gate as any other tool call when run.
public struct Skill: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var summary: String
    public var steps: [SkillStep]
    public var createdAt: Date
    public var updatedAt: Date
    public var uses: Int

    public init(
        id: UUID = UUID(),
        name: String,
        summary: String = "",
        steps: [SkillStep],
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        uses: Int = 0
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.steps = steps
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.uses = uses
    }
}

public enum SkillError: Error, Equatable, Sendable {
    case invalidName
    case tooManySteps
    case emptySteps
    case tooLarge
    case notFound
    case ioFailed
}

extension SkillError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidName:
            return "A skill name must be 1 to 48 letters, digits, spaces, hyphens or underscores."
        case .tooManySteps:
            return "A skill can have at most 40 steps."
        case .emptySteps:
            return "A skill needs at least one step."
        case .tooLarge:
            return "A skill can be at most 32 KB."
        case .notFound:
            return "That skill was not found."
        case .ioFailed:
            return "The skill could not be read or written."
        }
    }
}

/// Stores skills as one JSON file per skill in `~/Library/Application
/// Support/Mac/skills` (or an injected directory for tests). Files are
/// keyed by a slug of the skill name; lookups are case-insensitive by name.
@MainActor
public final class SkillStore {
    public static let maxNameLength = 48
    public static let maxSteps = 40
    public static let maxBytes = 32 * 1024

    public static let shared = SkillStore()

    public nonisolated static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Mac", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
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

    // MARK: - Reading

    /// All valid skills, most recently updated first. Corrupt files are skipped.
    public func list() -> [Skill] {
        scan().map(\.skill).sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            let leftName = lhs.name.lowercased()
            let rightName = rhs.name.lowercased()
            if leftName != rightName {
                return leftName < rightName
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public func load(named name: String) throws -> Skill {
        guard let wanted = Self.normalizedName(name) else {
            throw SkillError.invalidName
        }
        guard let entry = scan().first(where: {
            $0.skill.name.caseInsensitiveCompare(wanted) == .orderedSame
        }) else {
            throw SkillError.notFound
        }
        return entry.skill
    }

    /// Case-insensitive lookup that returns `nil` instead of throwing.
    public func find(named name: String) -> Skill? {
        guard let wanted = Self.normalizedName(name) else {
            return nil
        }
        return scan().first(where: {
            $0.skill.name.caseInsensitiveCompare(wanted) == .orderedSame
        })?.skill
    }

    // MARK: - Writing

    /// Validates and writes a skill atomically. Saving a skill with the name
    /// of an existing one updates that record (same id and createdAt).
    /// Returns the stored skill, including the timestamps as persisted.
    @discardableResult
    public func save(_ skill: Skill) throws -> Skill {
        guard let name = Self.normalizedName(skill.name) else {
            throw SkillError.invalidName
        }
        guard !skill.steps.isEmpty else {
            throw SkillError.emptySteps
        }
        guard skill.steps.count <= Self.maxSteps else {
            throw SkillError.tooManySteps
        }

        let entries = scan()
        let byName = entries.first { $0.skill.name.caseInsensitiveCompare(name) == .orderedSame }
        let byID = entries.first { $0.skill.id == skill.id }
        let identity = byName ?? byID

        let now = Self.wholeSecond(clock())
        var stored = skill
        stored.name = name
        stored.id = identity?.skill.id ?? skill.id
        stored.createdAt = Self.wholeSecond(identity?.skill.createdAt ?? skill.createdAt)
        stored.updatedAt = max(now, stored.createdAt)
        stored.uses = max(0, skill.uses)

        let data = try Self.encode(stored)
        guard data.count <= Self.maxBytes else {
            throw SkillError.tooLarge
        }

        let target = targetURL(for: name, entries: entries)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: target, options: [.atomic])
        } catch {
            throw SkillError.ioFailed
        }

        // Remove stale files for the same record (renamed by id) or same name
        // at another path so one logical skill stays one file.
        let targetPath = target.standardizedFileURL.path
        for entry in entries {
            if entry.url.standardizedFileURL.path == targetPath { continue }
            let sameID = entry.skill.id == stored.id
            let sameName = entry.skill.name.caseInsensitiveCompare(name) == .orderedSame
            if sameID || sameName {
                try? FileManager.default.removeItem(at: entry.url)
            }
        }
        return stored
    }

    public func delete(id: UUID) throws {
        let matches = scan().filter { $0.skill.id == id }
        guard !matches.isEmpty else {
            throw SkillError.notFound
        }
        var failed = false
        for entry in matches {
            do {
                try FileManager.default.removeItem(at: entry.url)
            } catch {
                failed = true
            }
        }
        if failed {
            throw SkillError.ioFailed
        }
    }

    /// Marks a skill as used and bumps its `updatedAt` so it sorts first.
    public func recordUse(id: UUID) throws {
        guard let entry = scan().first(where: { $0.skill.id == id }) else {
            throw SkillError.notFound
        }
        var updated = entry.skill
        updated.uses = updated.uses == Int.max ? Int.max : max(0, updated.uses) + 1
        _ = try save(updated)
    }

    /// Removes every skill file in this store's directory.
    public func clear() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls where url.pathExtension.lowercased() == "json" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Validation

    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxNameLength else {
            return false
        }
        var hasNonSpace = false
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if value == 32 { continue }
            hasNonSpace = true
            let isUpper = value >= 65 && value <= 90
            let isLower = value >= 97 && value <= 122
            let isDigit = value >= 48 && value <= 57
            let isDash = value == 45
            let isUnderscore = value == 95
            if !(isUpper || isLower || isDigit || isDash || isUnderscore) {
                return false
            }
        }
        return hasNonSpace
    }

    /// Trims surrounding whitespace and returns the name if it is valid.
    static func normalizedName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isValidName(trimmed) ? trimmed : nil
    }

    // MARK: - Files

    private struct Entry {
        let url: URL
        let skill: Skill
    }

    private func scan() -> [Entry] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var entries: [Entry] = []
        for url in urls where url.pathExtension.lowercased() == "json" {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            guard let data = try? Data(contentsOf: url) else { continue }
            guard let skill = Self.decode(data) else { continue }
            // A file that decodes but breaks the name rules is treated as corrupt.
            guard Self.normalizedName(skill.name) != nil else { continue }
            entries.append(Entry(url: url, skill: skill))
        }
        return entries
    }

    private func targetURL(for name: String, entries: [Entry]) -> URL {
        let base = Self.slug(for: name)
        let plain = directory.appendingPathComponent(base + ".json", isDirectory: false)
        let plainPath = plain.standardizedFileURL.path
        if let existing = entries.first(where: { $0.url.standardizedFileURL.path == plainPath }),
           existing.skill.name.caseInsensitiveCompare(name) != .orderedSame {
            let suffixed = base + "-" + Self.stableSuffix(name) + ".json"
            return directory.appendingPathComponent(suffixed, isDirectory: false)
        }
        return plain
    }

    /// Lowercase name with spaces turned into dashes. Every character is
    /// already restricted to ASCII letters, digits, `-` and `_`.
    static func slug(for name: String) -> String {
        name.lowercased().replacingOccurrences(of: " ", with: "-")
    }

    /// FNV-1a of the lowercased name, used only to separate two names whose
    /// plain slugs collide (for example "A B" and "A-B").
    static func stableSuffix(_ name: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in name.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    private static func encode(_ skill: Skill) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(skill)
        } catch {
            throw SkillError.ioFailed
        }
    }

    private static func decode(_ data: Data) -> Skill? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Skill.self, from: data)
    }

    /// JSON ISO8601 dates have one-second resolution, so truncate before
    /// storing to keep what `save` returns identical to what `load` reads.
    static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
