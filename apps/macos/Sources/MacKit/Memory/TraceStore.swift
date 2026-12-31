import Foundation

/// One metadata-only trace record. There is deliberately no field for
/// screen text, speech, typed text, model replies, tool arguments or keys:
/// only identifiers, timings and error codes belong here.
public struct TraceEvent: Codable, Equatable, Sendable {
    public var id: UUID
    public var timestamp: Date
    /// Short category such as `state`, `step`, `tool`, `notice` or `turn`.
    public var kind: String
    /// Event or tool name (never content).
    public var name: String
    public var durationMs: Int?
    /// Stable protocol error/notice code, if any.
    public var code: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date,
        kind: String,
        name: String,
        durationMs: Int? = nil,
        code: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.name = name
        self.durationMs = durationMs
        self.code = code
    }
}

/// Bounded in-memory ring of trace metadata. Nothing is written to disk
/// unless the caller explicitly exports it, and the stored fields cannot
/// carry content.
@MainActor
public final class TraceStore {
    public let capacity: Int
    private let clock: () -> Date
    private var events: [TraceEvent] = []

    public init(capacity: Int = 500, clock: @escaping () -> Date = Date.init) {
        self.capacity = max(1, capacity)
        self.clock = clock
    }

    public var count: Int { events.count }

    @discardableResult
    public func append(kind: String, name: String, durationMs: Int? = nil, code: String? = nil) -> TraceEvent {
        let event = TraceEvent(
            timestamp: clock(),
            kind: kind,
            name: name,
            durationMs: durationMs,
            code: code
        )
        events.append(event)
        if events.count > capacity {
            events.removeFirst(events.count - capacity)
        }
        return event
    }

    /// The most recent events (up to `limit`), oldest first.
    public func recent(limit: Int = 50) -> [TraceEvent] {
        guard limit > 0 else { return [] }
        return Array(events.suffix(limit))
    }

    /// All retained events as pretty-printed JSON with ISO8601 timestamps.
    public func exportJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(events)
    }

    /// All retained events as a Markdown table of time, kind, name, ms and
    /// code. Cells are flattened so the table stays valid.
    public func exportMarkdown() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        var lines = [
            "# Trace",
            "",
            "| Time | Kind | Name | Ms | Code |",
            "| --- | --- | --- | --- | --- |",
        ]
        for event in events {
            let time = formatter.string(from: event.timestamp)
            let duration = event.durationMs.map { String($0) } ?? ""
            let code = event.code.map(Self.markdownCell) ?? ""
            lines.append(
                "| \(time) | \(Self.markdownCell(event.kind)) | \(Self.markdownCell(event.name)) | \(duration) | \(code) |"
            )
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func clear() {
        events.removeAll()
    }

    private static func markdownCell(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "|", with: "\\|")
    }
}
