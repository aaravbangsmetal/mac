import Foundation

/// High-level helper used by the app to remember screen excerpts and answer questions
/// such as "what did that error say?" from local, encrypted screen memory.
///
/// It never logs queries, results, titles or text. All formatting is bounded so the
/// recalled snippet stays small for local display.
public final class ScreenMemoryRecall {
    public static let emptyMessage = "Nothing stored..."
    public static let unavailableMessage = "Screen memory is unavailable."
    public static let maxEntries = 6
    public static let maxCharacters = 1200
    public static let maxExcerptCharacters = 220

    private let store: ScreenMemoryStore

    public init(store: ScreenMemoryStore) {
        self.store = store
    }

    /// Returns compact lines for matching entries:
    /// `[2m ago] App — Title: excerpt`, with `[redacted]` preserved.
    /// Returns `Nothing stored...` when memory is disabled or has no match.
    @MainActor
    public func recall(query: String, now: Date = Date()) async -> String {
        localText(query: query, now: now)
    }

    func localText(query: String, now: Date) -> String {
        let results: [ScreenMemoryEntry]
        do {
            results = try store.search(query, limit: Self.maxEntries)
        } catch {
            return Self.unavailableMessage
        }
        guard !results.isEmpty else { return Self.emptyMessage }

        var lines: [String] = []
        var used = 0
        for entry in results.prefix(Self.maxEntries) {
            let line = Self.format(entry: entry, now: now)
            let separatorCount = lines.isEmpty ? 0 : 1
            let remaining = Self.maxCharacters - used - separatorCount
            if remaining <= 0 { break }
            if line.count <= remaining {
                lines.append(line)
                used += separatorCount + line.count
            } else {
                if remaining > 1 {
                    let prefix = String(line.prefix(remaining - 1))
                    lines.append(prefix + "…")
                }
                break
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Records a screen excerpt when memory is enabled. Sensitive or empty excerpts are skipped.
    /// Errors are swallowed on purpose: memory is best-effort and never interferes with a turn.
    @discardableResult
    public func remember(
        app: String,
        title: String,
        text: String,
        isSensitive: Bool = false,
        at date: Date = Date()
    ) -> ScreenMemoryEntry? {
        guard store.isEnabled else { return nil }
        guard let entry = ScreenMemoryRecorder.entry(
            app: app,
            title: title,
            text: text,
            isSensitive: isSensitive,
            at: date
        ) else {
            return nil
        }
        do {
            return try store.record(entry)
        } catch {
            return nil
        }
    }

    /// Forgets every stored excerpt. Settings and the key are kept.
    public func clear() {
        try? store.forgetAll()
    }

    // MARK: - Formatting

    private static func format(entry: ScreenMemoryEntry, now: Date) -> String {
        let age = relativeAge(from: entry.timestamp, to: now)
        let app = entry.app.isEmpty ? "Unknown" : entry.app
        let title = entry.windowTitle
        let source = title.isEmpty ? app : "\(app) — \(title)"
        let excerpt = excerpt(from: entry.text)
        return "[\(age)] \(source): \(excerpt)"
    }

    private static func relativeAge(from date: Date, to now: Date) -> String {
        let rawSeconds = now.timeIntervalSince(date)
        let seconds = rawSeconds > 0 ? Int(min(rawSeconds, 365 * 24 * 60 * 60)) : 0
        if seconds < 60 { return "\(seconds)s ago" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    private static func excerpt(from text: String) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if collapsed.count <= maxExcerptCharacters { return collapsed }
        return String(collapsed.prefix(maxExcerptCharacters - 1)) + "…"
    }
}
