import Foundation

/// Corrects a small set of misheard words in a transcript against names that
/// are visibly on screen.
///
/// The corrector is deliberately conservative: only whole words of at least
/// four letters, differing from a visible word by at most two edits, are
/// replaced, and only when exactly one visible spelling is the best match.
/// Replacements keep the visible label's exact casing. The function is pure
/// and never touches screen APIs; the caller supplies visible text.
public enum VisibleNameCorrector {
    public struct Options: Sendable, Equatable {
        public var minimumWordLength: Int
        public var maximumEdits: Int
        public var maximumVisibleWords: Int

        public init(minimumWordLength: Int = 4, maximumEdits: Int = 2, maximumVisibleWords: Int = 400) {
            self.minimumWordLength = max(1, minimumWordLength)
            self.maximumEdits = max(0, maximumEdits)
            self.maximumVisibleWords = max(1, maximumVisibleWords)
        }
    }

    /// Words that are too common to trust a fuzzy match against screen text.
    /// Correction would otherwise turn ordinary phrasing into a visible label.
    private static let ignoredLowercaseWords: Set<String> = [
        "with", "this", "that", "these", "those", "them", "then", "than",
        "what", "when", "where", "which", "while", "will", "would", "could",
        "should", "have", "from", "into", "onto", "your", "ours", "their",
        "there", "here", "open", "close", "click", "press", "type", "write",
        "read", "show", "hide", "scroll", "stop", "start", "please", "about",
        "screen", "window", "button", "field", "text", "page", "file", "folder",
        "also", "just", "more", "most", "some", "such", "only", "over", "under",
        "again", "very", "much", "many", "each", "every", "both", "either",
        "neither", "other", "another", "same", "done", "does", "were", "been",
        "being", "might", "must", "shall", "make", "made", "take", "give",
    ]

    /// Returns `text` with eligible words corrected to visible spellings.
    public static func correct(
        text: String,
        visibleText: String,
        options: Options = Options()
    ) -> String {
        guard !text.isEmpty, !visibleText.isEmpty else { return text }
        let visibleTable = visibleWords(from: visibleText, limit: options.maximumVisibleWords)
        guard !visibleTable.isEmpty else { return text }

        var output: [String] = []
        output.reserveCapacity(text.count / 3)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter {
                var end = index
                while end < text.endIndex, text[end].isLetter {
                    end = text.index(after: end)
                }
                let word = String(text[index..<end])
                output.append(correctedWord(word, visible: visibleTable, options: options))
                index = end
            } else {
                output.append(String(character))
                index = text.index(after: index)
            }
        }
        return output.joined()
    }

    /// Exact-case visible words keyed by lowercase spelling.
    static func visibleWords(from visibleText: String, limit: Int) -> [String: String] {
        var table: [String: String] = [:]
        var count = 0
        let tokens = visibleText.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        for token in tokens {
            guard count < limit else { break }
            let word = String(token)
            guard word.count >= 4, word.allSatisfy({ $0.isLetter }) else { continue }
            let lower = word.lowercased()
            if ignoredLowercaseWords.contains(lower) { continue }
            if let existing = table[lower] {
                // Keep the first casing we saw for a lowercase form; mixed
                // casings within one word are ignored as ambiguous.
                if existing != word {
                    table[lower] = existing
                }
            } else {
                table[lower] = word
                count += 1
            }
        }
        return table
    }

    private static func correctedWord(
        _ word: String,
        visible: [String: String],
        options: Options
    ) -> String {
        guard word.count >= options.minimumWordLength else { return word }
        let lower = word.lowercased()
        if let exact = visible[lower] {
            return exact
        }
        // Already exact case match? handled by lowercase lookup above.
        var bestWord: String?
        var bestDistance = options.maximumEdits + 1
        var tied = false

        for (visibleLower, canonical) in visible {
            guard visibleLower.count >= options.minimumWordLength else { continue }
            guard abs(visibleLower.count - lower.count) <= options.maximumEdits else { continue }
            let distance = editDistance(lower, visibleLower, limit: options.maximumEdits)
            guard distance <= options.maximumEdits else { continue }
            if distance < bestDistance {
                bestDistance = distance
                bestWord = canonical
                tied = false
            } else if distance == bestDistance, canonical != bestWord {
                tied = true
            }
        }
        guard !tied, let bestWord else { return word }
        return bestWord
    }

    /// Optimal string alignment distance (insert, delete, substitute and
    /// adjacent transposition), capped at `limit + 1` for early exit.
    public static func editDistance(_ lhs: String, _ rhs: String, limit: Int) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previousPrevious = [Int](repeating: 0, count: b.count + 1)
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var value = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    value = min(value, previousPrevious[j - 2] + 1)
                }
                current[j] = value
            }
            previousPrevious = previous
            previous = current
            current = [Int](repeating: 0, count: b.count + 1)
            _ = i
        }
        return min(previous[b.count], limit + 1)
    }
}
