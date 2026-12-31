import Foundation

/// Masks common secret shapes in text before it is stored or recalled.
///
/// Redaction is one-way and best-effort: masked text is replaced with `[redacted]`
/// and is never unmasked. It is a safety net, not a substitute for skipping
/// sensitive fields before they ever reach screen memory.
public enum ScreenMemoryRedactor {
    public static let placeholder = "[redacted]"

    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for rule in RedactionPatterns.shared.rules {
            result = rule.apply(to: result)
        }
        return result
    }
}

/// Sanitises entries before storage: redact, trim labels, cap sizes.
enum ScreenMemorySanitizer {
    static func label(_ raw: String) -> String {
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let redacted = ScreenMemoryRedactor.redact(collapsed)
        return String(redacted.prefix(ScreenMemoryLimits.maxLabelCharacters))
    }

    static func text(_ raw: String) -> String {
        let redacted = ScreenMemoryRedactor.redact(raw)
        let trimmed = redacted.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScreenMemoryLimits.truncateUTF8(trimmed, to: ScreenMemoryLimits.maxTextBytes)
    }

    static func entry(_ entry: ScreenMemoryEntry) -> ScreenMemoryEntry {
        var copy = entry
        copy.app = label(entry.app)
        copy.windowTitle = label(entry.windowTitle)
        copy.text = text(entry.text)
        copy.isSensitive = false
        return copy
    }
}

/// Builds a storable excerpt from a screen read.
///
/// Returns `nil` for sensitive content and for text that is empty after trimming.
/// Secrets are redacted before truncation so a secret cut at the size limit cannot leak a prefix.
public enum ScreenMemoryRecorder {
    public static func entry(
        app: String,
        title: String,
        text: String,
        isSensitive: Bool,
        at date: Date = Date()
    ) -> ScreenMemoryEntry? {
        guard !isSensitive else { return nil }
        let raw = ScreenMemoryEntry(
            id: UUID(),
            timestamp: date,
            app: app,
            windowTitle: title,
            text: text,
            isSensitive: false
        )
        let sanitized = ScreenMemorySanitizer.entry(raw)
        guard !sanitized.text.isEmpty else { return nil }
        return sanitized
    }
}

private struct RedactionRule: Sendable {
    let regex: NSRegularExpression
    let template: String

    func apply(to text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

/// Compiled regular expressions. `NSRegularExpression` is immutable and documented as
/// thread-safe, so sharing the compiled rules is safe.
private final class RedactionPatterns: @unchecked Sendable {
    static let shared = RedactionPatterns()
    let rules: [RedactionRule]

    private init() {
        let labels = "password|passwd|pwd|passphrase|passcode|secret|client[_-]?secret|token|access[_-]?token|refresh[_-]?token|id[_-]?token|session[_-]?id|sessionid|api[_-]?key|apikey|access[_-]?key|private[_-]?key|authorization|auth|bearer|key"
        let doubleQuoted = #"(?i)(["']?)\b("# + labels + #")\b(["']?)(\s*[:=]\s*)"(?!\[redacted\]")([^"\n]+)""#
        let singleQuoted = #"(?i)(["']?)\b("# + labels + #")\b(["']?)(\s*[:=]\s*)'(?!\[redacted\]')([^'\n]+)'"#
        let unquoted = #"(?i)(["']?)\b("# + labels + #")\b(["']?)(\s*[:=]\s*)(?!\[redacted\])([^\s"'&,;\}\)\]]{3,})"#

        let specs: [(pattern: String, template: String, caseInsensitive: Bool)] = [
            // PEM private key blocks (complete first, then any unterminated block to end of text).
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#, "[redacted]", false),
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*"#, "[redacted]", false),
            // Authorization schemes.
            (#"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{4,}"#, "$1 [redacted]", true),
            // Well-known API token prefixes.
            (#"(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{8,}"#, "[redacted]", true),
            (#"(?<![A-Za-z0-9_])sk_(?:live|test)_[A-Za-z0-9]{8,}"#, "[redacted]", true),
            (#"(?<![A-Za-z0-9_])gh[pousr]_[A-Za-z0-9]{8,}"#, "[redacted]", true),
            (#"(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{8,}"#, "[redacted]", true),
            (#"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{10,}"#, "[redacted]", false),
            (#"(?<![A-Za-z0-9_-])xox[baprs]-[A-Za-z0-9-]{6,}"#, "[redacted]", true),
            (#"(?<![A-Za-z0-9_-])glpat-[A-Za-z0-9_-]{8,}"#, "[redacted]", true),
            (#"(?<![A-Za-z0-9_-])AKIA[0-9A-Z]{12,}"#, "[redacted]", false),
            // Key/value assignments, quoted and unquoted.
            (doubleQuoted, #"$1$2$3$4"[redacted]""#, true),
            (singleQuoted, #"$1$2$3$4'[redacted]'"#, true),
            (unquoted, "$1$2$3$4[redacted]", true),
            // Email addresses.
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "[redacted]", false),
            // Card-like digit runs: 13-19 digits, optionally grouped by spaces or hyphens.
            (#"(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)"#, "[redacted]", false),
        ]

        rules = specs.compactMap { spec in
            let options: NSRegularExpression.Options = spec.caseInsensitive ? [.caseInsensitive] : []
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: options) else {
                return nil
            }
            return RedactionRule(regex: regex, template: spec.template)
        }
    }
}
