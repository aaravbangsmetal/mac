import Foundation
import Observation

public enum TimelineKind: String, Codable, Sendable {
    case utterance
    case step
    case answer
    case notice
}

public struct TimelineEntry: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var kind: TimelineKind
    public var text: String

    public init(id: UUID = UUID(), date: Date = Date(), kind: TimelineKind, text: String) {
        self.id = id
        self.date = date
        self.kind = kind
        self.text = text
    }
}

/// Bounded, in-memory history of what happened during a session. It is
/// never written to disk and never logged; it exists only while Mac runs.
@MainActor
@Observable
public final class TimelineStore {
    public let capacity: Int
    private let clock: () -> Date
    private var entries: [TimelineEntry] = []

    public init(capacity: Int = 200, clock: @escaping () -> Date = Date.init) {
        self.capacity = max(1, capacity)
        self.clock = clock
    }

    public var count: Int { entries.count }

    @discardableResult
    public func add(kind: TimelineKind, text: String) -> TimelineEntry {
        let entry = TimelineEntry(date: clock(), kind: kind, text: text)
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        return entry
    }

    /// The most recent entries (up to `limit`), oldest first.
    public func recent(limit: Int = 200) -> [TimelineEntry] {
        guard limit > 0 else { return [] }
        return Array(entries.suffix(limit))
    }

    public func clear() {
        entries.removeAll()
    }
}
