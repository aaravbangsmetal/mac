import Foundation

/// Structured progress saved after a multi-step task so a later request can
/// offer to continue. It holds only short summaries and completed operation
/// names — never raw speech, typed content, model replies or screenshots.
public struct TaskCheckpoint: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var goal: String
    /// Summaries of steps that finished successfully.
    public var completedSteps: [String]
    /// Summaries of steps still expected.
    public var remainingSteps: [String]
    public var targetApp: String
    public var targetTitle: String
    public var createdAt: Date
    public var updatedAt: Date
    /// Explicit consent marker. Only records with `true` are stored or read.
    public var consent: Bool

    public init(
        id: UUID = UUID(),
        goal: String,
        completedSteps: [String] = [],
        remainingSteps: [String] = [],
        targetApp: String = "",
        targetTitle: String = "",
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        consent: Bool
    ) {
        self.id = id
        self.goal = goal
        self.completedSteps = completedSteps
        self.remainingSteps = remainingSteps
        self.targetApp = targetApp
        self.targetTitle = targetTitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.consent = consent
    }
}

public enum TaskCheckpointError: Error, Equatable, Sendable {
    case disabled
    case consentRequired
    case invalidGoal
    case notFound
    case ioFailed
}

/// Persisted task checkpoints. Storage is opt-in (`isEnabled` defaults to
/// `false`) and every record carries an explicit consent flag. Goals and step
/// summaries are redacted with `ScreenMemoryRedactor` and capped before they
/// reach disk.
@MainActor
public final class TaskCheckpointStore {
    public static let maxCheckpoints = 50
    public static let maxGoalLength = 200
    public static let maxStepLength = 160
    public static let maxStepsPerList = 20
    public static let maxAppLength = 128
    public static let fileName = "checkpoints.json"
    public static let enabledDefaultsKey = "mac.checkpoints.enabled"

    public static let shared = TaskCheckpointStore()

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
    private var inMemoryEnabled = false

    public init() {
        self.directory = Self.defaultDirectory
        self.clock = Date.init
        self.defaults = .standard
    }

    public init(directory: URL, clock: @escaping () -> Date = Date.init, defaults: UserDefaults? = nil) {
        self.directory = directory
        self.clock = clock
        self.defaults = defaults
    }

    private var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    // MARK: - Consent

    /// Defaults to off. Turning it off immediately refuses new saves and
    /// hides existing checkpoints from model tools; records stay listed in
    /// Settings so the user can review or delete them.
    public var isEnabled: Bool {
        get {
            guard let defaults else { return inMemoryEnabled }
            return defaults.bool(forKey: Self.enabledDefaultsKey)
        }
        set {
            if let defaults {
                defaults.set(newValue, forKey: Self.enabledDefaultsKey)
            } else {
                inMemoryEnabled = newValue
            }
        }
    }

    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
    }

    // MARK: - Reading

    /// Stored checkpoints, most recently updated first.
    public func list() -> [TaskCheckpoint] {
        load().sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public func find(id: UUID) -> TaskCheckpoint? {
        load().first(where: { $0.id == id })
    }

    /// Recent checkpoints for one app, matched case-insensitively.
    public func recent(forApp app: String, limit: Int = 5) -> [TaskCheckpoint] {
        guard limit > 0, let wanted = Self.normalizedApp(app) else { return [] }
        return Array(list().filter {
            $0.targetApp.caseInsensitiveCompare(wanted) == .orderedSame
        }.prefix(limit))
    }

    /// Checkpoints shown to the model. Empty unless the user opted in.
    public func retrievable() -> [TaskCheckpoint] {
        guard isEnabled else { return [] }
        return list()
    }

    // MARK: - Writing

    /// Validates, redacts and saves one checkpoint. Requires both the store
    /// toggle and the record's own consent flag.
    @discardableResult
    public func save(
        goal: String,
        completedSteps: [String] = [],
        remainingSteps: [String] = [],
        targetApp: String = "",
        targetTitle: String = "",
        consent: Bool
    ) throws -> TaskCheckpoint {
        guard isEnabled else { throw TaskCheckpointError.disabled }
        guard consent else { throw TaskCheckpointError.consentRequired }
        let cleanedGoal = Self.clean(goal, limit: Self.maxGoalLength)
        guard !cleanedGoal.isEmpty else { throw TaskCheckpointError.invalidGoal }

        var checkpoint = TaskCheckpoint(
            goal: cleanedGoal,
            completedSteps: Self.cleanSteps(completedSteps),
            remainingSteps: Self.cleanSteps(remainingSteps),
            targetApp: Self.clean(targetApp, limit: Self.maxAppLength),
            targetTitle: Self.clean(targetTitle, limit: Self.maxAppLength),
            createdAt: Self.wholeSecond(clock()),
            consent: true
        )
        checkpoint.updatedAt = checkpoint.createdAt

        var all = load()
        all.removeAll { $0.id == checkpoint.id }
        all.append(checkpoint)
        if all.count > Self.maxCheckpoints {
            all.sort { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            all.removeFirst(all.count - Self.maxCheckpoints)
        }
        try persist(all)
        return checkpoint
    }

    public func delete(id: UUID) throws {
        var all = load()
        let before = all.count
        all.removeAll { $0.id == id }
        guard all.count != before else { throw TaskCheckpointError.notFound }
        try persist(all)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Cleaning

    static func normalizedApp(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxAppLength else { return nil }
        return trimmed
    }

    /// Redacts secrets, collapses whitespace and bounds the result.
    static func clean(_ raw: String, limit: Int) -> String {
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let redacted = ScreenMemoryRedactor.redact(collapsed)
        guard limit > 0, redacted.count > limit else { return redacted }
        return String(redacted.prefix(limit))
    }

    static func cleanSteps(_ steps: [String]) -> [String] {
        var result: [String] = []
        for step in steps {
            let cleaned = clean(step, limit: maxStepLength)
            guard !cleaned.isEmpty else { continue }
            result.append(cleaned)
            if result.count == maxStepsPerList { break }
        }
        return result
    }

    // MARK: - Persistence

    private func load() -> [TaskCheckpoint] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let raw = try? decoder.decode([TaskCheckpoint].self, from: data) else { return [] }
        var live: [TaskCheckpoint] = []
        var seen = Set<UUID>()
        for var item in raw {
            guard item.consent else { continue }
            item.goal = Self.clean(item.goal, limit: Self.maxGoalLength)
            guard !item.goal.isEmpty, seen.insert(item.id).inserted else { continue }
            item.completedSteps = Self.cleanSteps(item.completedSteps)
            item.remainingSteps = Self.cleanSteps(item.remainingSteps)
            item.targetApp = Self.clean(item.targetApp, limit: Self.maxAppLength)
            item.targetTitle = Self.clean(item.targetTitle, limit: Self.maxAppLength)
            item.createdAt = Self.wholeSecond(item.createdAt)
            item.updatedAt = max(Self.wholeSecond(item.updatedAt), item.createdAt)
            live.append(item)
        }
        guard live.count > Self.maxCheckpoints else { return live }
        return Array(live.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }.prefix(Self.maxCheckpoints))
    }

    private func persist(_ checkpoints: [TaskCheckpoint]) throws {
        let sorted = checkpoints.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(sorted)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            throw TaskCheckpointError.ioFailed
        }
    }

    /// JSON ISO8601 dates have one-second resolution.
    static func wholeSecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
