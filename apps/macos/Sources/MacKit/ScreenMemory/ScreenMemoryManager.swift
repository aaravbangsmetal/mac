import Foundation

/// Text supplied by one user-requested read. The caller must identify sensitive contexts.
public struct ScreenMemorySnapshot: Sendable {
    public let app: String
    public let title: String
    public let text: String
    public let isSensitive: Bool

    public init(app: String, title: String, text: String, isSensitive: Bool) {
        self.app = app
        self.title = title
        self.text = text
        self.isSensitive = isSensitive
    }
}

/// App-local lifecycle for explicit screen capture and recall.
public actor ScreenMemoryManager {
    public static let shared = ScreenMemoryManager(
        store: ScreenMemoryStore(
            directory: ScreenMemoryStore.defaultDirectory,
            defaults: ScreenMemoryDefaults(.standard)
        )
    )

    private let store: ScreenMemoryStore
    private let recallFormatter: ScreenMemoryRecall
    private var captureGeneration: UInt64 = 0

    /// Transfers exclusive ownership of a store to the manager.
    public init(store: sending ScreenMemoryStore) {
        self.store = store
        self.recallFormatter = ScreenMemoryRecall(store: store)
    }

    /// Creates the store and takes ownership of it in one step, without
    /// requiring the caller to hand over an already constructed object.
    public init(
        directory: URL = ScreenMemoryStore.defaultDirectory,
        keyProvider: any ScreenMemoryKeyProviding = KeychainScreenMemoryKeyProvider(),
        clock: @escaping @Sendable () -> Date = Date.init,
        defaults: ScreenMemoryDefaults? = nil
    ) {
        let store = ScreenMemoryStore(
            directory: directory,
            keyProvider: keyProvider,
            clock: clock,
            defaults: defaults
        )
        self.store = store
        self.recallFormatter = ScreenMemoryRecall(store: store)
    }

    public var settings: ScreenMemorySettings {
        ScreenMemorySettings(
            enabled: store.isEnabled,
            retentionMinutes: store.retentionMinutes,
            maxEntries: store.maxEntries
        )
    }

    public func setEnabled(_ enabled: Bool) throws {
        if !enabled {
            captureGeneration &+= 1
        }
        try store.setEnabled(enabled)
    }

    public func setRetentionMinutes(_ minutes: Int) throws {
        try store.setRetentionMinutes(minutes)
    }

    /// Call from an explicit user action. A nil, sensitive, blank or invalidated read is skipped.
    /// Returns whether an excerpt was saved and propagates structural storage errors.
    @discardableResult
    public func capture(
        readText: @MainActor @Sendable () async -> ScreenMemorySnapshot?
    ) async throws -> Bool {
        guard store.isEnabled, !Task.isCancelled else { return false }
        let generation = captureGeneration
        guard let snapshot = await readText(),
              generation == captureGeneration,
              store.isEnabled,
              !Task.isCancelled,
              !snapshot.isSensitive
        else { return false }

        do {
            try store.record(ScreenMemoryEntry(
                timestamp: store.now,
                app: snapshot.app,
                windowTitle: snapshot.title,
                text: snapshot.text,
                isSensitive: snapshot.isSensitive
            ))
            return true
        } catch ScreenMemoryError.emptyContent {
            return false
        }
    }

    /// Returns bounded text for local display.
    public func recall(query: String) -> String {
        do {
            try store.purgeExpired()
        } catch {
            return ScreenMemoryRecall.unavailableMessage
        }
        return recallFormatter.localText(query: query, now: store.now)
    }

    public func clear() throws {
        captureGeneration &+= 1
        try store.forgetAll()
    }
}
