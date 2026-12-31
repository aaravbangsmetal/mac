import Foundation

/// Tuning for ``TurnEndpoint``.
public struct EndpointerConfig: Sendable, Equatable {
    public var baseSilenceMs: Double
    public var shortUtteranceMs: Double
    public var continuationSilenceMs: Double
    public var maxWaitMs: Double
    public var continuationWords: [String]
    public var minWordsBeforeShortCommit: Int

    public init(
        baseSilenceMs: Double = 450,
        shortUtteranceMs: Double = 700,
        continuationSilenceMs: Double = 1800,
        maxWaitMs: Double = 5000,
        continuationWords: [String] = [
            "and", "or", "but", "to", "of", "with", "the", "a", "an", "then",
            "because", "for", "in", "on", "at", "so", "which", "that",
        ],
        minWordsBeforeShortCommit: Int = 4
    ) {
        self.baseSilenceMs = baseSilenceMs
        self.shortUtteranceMs = shortUtteranceMs
        self.continuationSilenceMs = continuationSilenceMs
        self.maxWaitMs = maxWaitMs
        self.continuationWords = continuationWords
        self.minWordsBeforeShortCommit = minWordsBeforeShortCommit
    }
}

public enum EndpointDecision: Equatable, Sendable {
    case keepListening
    case commit
    case commitSoon
}

/// Decides when a growing transcript has stopped.
///
/// The endpoint looks only at text and timing: how long the partial has been
/// unchanged, whether the last word opens a continuation ("and", "the", ...),
/// trailing punctuation, and how many words have arrived. It never decides
/// what the user meant — only whether waiting longer is likely to help.
public struct TurnEndpoint: Sendable {
    /// Fraction of the required silence after which `.commitSoon` is returned
    /// so the UI can hint that the turn is about to end.
    public static let commitSoonFraction: Double = 0.7

    public let config: EndpointerConfig
    public private(set) var partial: String = ""
    public private(set) var requiredSilenceMs: Double = 0
    public private(set) var lastDecision: EndpointDecision = .keepListening
    private var lastChangeMs: Double?

    public init(config: EndpointerConfig = EndpointerConfig()) {
        self.config = config
    }

    public var hasText: Bool { lastChangeMs != nil }

    /// True when the current partial ends in a way that invites more words
    /// (continuation word, comma, dash or ellipsis).
    public var isContinuation: Bool {
        !partial.isEmpty && Self.endsWithContinuation(partial, words: continuationWordSet)
    }

    private var continuationWordSet: Set<String> {
        Set(config.continuationWords.map { $0.lowercased() })
    }

    /// Feeds the latest partial and the current time. Text that has not
    /// changed keeps its original change timestamp, so repeated partials do
    /// not restart the silence clock.
    public mutating func update(partial newPartial: String, nowMs: Double) -> EndpointDecision {
        let normalized = Self.normalize(newPartial)
        guard !normalized.isEmpty else {
            reset()
            return .keepListening
        }

        if normalized != partial || lastChangeMs == nil {
            partial = normalized
            lastChangeMs = nowMs
        }

        requiredSilenceMs = requiredSilence(for: normalized)
        let changedAt = lastChangeMs ?? nowMs
        let elapsed = max(0, nowMs - changedAt)

        let decision: EndpointDecision
        if elapsed >= requiredSilenceMs {
            decision = .commit
        } else if requiredSilenceMs > 0, elapsed >= requiredSilenceMs * Self.commitSoonFraction {
            decision = .commitSoon
        } else {
            decision = .keepListening
        }
        lastDecision = decision
        return decision
    }

    public mutating func reset() {
        partial = ""
        requiredSilenceMs = 0
        lastDecision = .keepListening
        lastChangeMs = nil
    }

    /// How long the text must stay unchanged before it can be committed.
    public func requiredSilence(for text: String) -> Double {
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty else { return 0 }

        let raw: Double
        if Self.endsWithContinuation(normalized, words: continuationWordSet) {
            raw = config.continuationSilenceMs
        } else if Self.endsWithSentencePunctuation(normalized)
                    || Self.wordCount(in: normalized) >= max(1, config.minWordsBeforeShortCommit) {
            raw = config.baseSilenceMs
        } else {
            // Few words with no closing punctuation: wait a little longer in
            // case the speaker is only pausing mid-thought.
            raw = config.shortUtteranceMs
        }
        let ceiling = config.maxWaitMs > 0 ? config.maxWaitMs : raw
        return max(0, min(raw, ceiling))
    }

    // MARK: - Text analysis

    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static let closingCharacters = CharacterSet(charactersIn: "\"'”’)]}")

    /// Drops trailing quotes/brackets so `"open notes."` still reads as a
    /// sentence ending and `wait..."` still reads as an ellipsis.
    static func contentEnd(of text: String) -> String {
        var candidate = normalize(text)
        while let last = candidate.last, let scalar = last.unicodeScalars.first,
              closingCharacters.contains(scalar) {
            candidate.removeLast()
        }
        return candidate
    }

    static func endsWithSentencePunctuation(_ text: String) -> Bool {
        let candidate = contentEnd(of: text)
        guard let last = candidate.last else { return false }
        guard last == "." || last == "!" || last == "?" else { return false }
        // A trailing ellipsis is a pause, not an ending.
        if last == "." && (candidate.hasSuffix("...") || candidate.hasSuffix("..")) {
            return false
        }
        return true
    }

    static func endsWithContinuation(_ text: String, words: Set<String>) -> Bool {
        let candidate = contentEnd(of: text)
        guard let last = candidate.last else { return false }

        // Comma, ellipsis, dash and clause separators all signal more is coming.
        if last == "," || last == ";" || last == ":" || last == "…" || last == "-"
            || last == "–" || last == "—" {
            return true
        }
        if candidate.hasSuffix("...") || candidate.hasSuffix("..") {
            return true
        }

        guard let lastWord = candidate.split(whereSeparator: { $0.isWhitespace }).last else {
            return false
        }
        let stripped = lastWord.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        return !stripped.isEmpty && words.contains(stripped)
    }

    /// Counts whitespace-separated tokens that contain at least one letter or
    /// digit, so a lone punctuation token does not count as a word.
    static func wordCount(in text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).reduce(into: 0) { count, token in
            if token.contains(where: { $0.isLetter || $0.isNumber }) {
                count += 1
            }
        }
    }
}
