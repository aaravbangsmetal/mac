import Foundation

public enum WakeResult: Equatable, Sendable {
    case notAddressed
    case wakeOnly
    case addressed(remainder: String)
}

/// Matches a wake phrase at the start of a transcript.
///
/// Words are compared lowercase with punctuation stripped. Phrase words of
/// three or more letters tolerate one edit (insert, delete, substitute or
/// adjacent swap) so a slightly wrong recognition still wakes; short words
/// such as "hi" and "ok" must match exactly. A phrase that is still growing
/// word by word does not wake until the recognizer finalizes it or the
/// silence threshold passes, so "hey ma…" never fires mid-phrase.
public struct WakePhraseMatcher: Sendable {
    /// Silence after the last transcript change needed to treat a bare wake
    /// phrase as finished.
    public static let wakeSilenceMs: Double = 350

    public var phrases: [String]

    public init(phrases: [String] = ["hey mac", "hi mac", "okay mac", "ok mac"]) {
        self.phrases = phrases
    }

    public func match(partial: String, isFinal: Bool, silenceMs: Double) -> WakeResult {
        let spoken = Self.words(partial)
        guard !spoken.isEmpty else { return .notAddressed }

        let settled = isFinal || silenceMs >= Self.wakeSilenceMs
        // Longest phrases first so "hey mac please" wins over "hey mac" and
        // leaves the smaller remainder.
        let targets = phrases
            .map(Self.words)
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        for target in targets {
            switch Self.matchPhrase(target: target, spoken: spoken, isFinal: isFinal) {
            case .noMatch, .incomplete:
                continue
            case .matched:
                if spoken.count > target.count {
                    let remainder = spoken[target.count...].joined(separator: " ")
                    return .addressed(remainder: remainder)
                }
                return settled ? .wakeOnly : .notAddressed
            }
        }
        return .notAddressed
    }

    // MARK: - Word comparison

    private enum PhraseOutcome {
        case matched
        case incomplete
        case noMatch
    }

    private static func matchPhrase(target: [String], spoken: [String], isFinal: Bool) -> PhraseOutcome {
        for (index, targetWord) in target.enumerated() {
            guard index < spoken.count else {
                // The recognizer has not produced this word yet. While the
                // transcript is still growing it may still arrive.
                return isFinal ? .noMatch : .incomplete
            }
            let spokenWord = spoken[index]
            if spokenWord == targetWord { continue }

            // A strict prefix of the target word is still being spoken; wait
            // for the word to finish instead of fuzzy-matching a fragment.
            if !isFinal, spokenWord.count < targetWord.count, targetWord.hasPrefix(spokenWord) {
                return .incomplete
            }

            if targetWord.count >= 3, withinOneEdit(spokenWord, targetWord) {
                continue
            }
            return .noMatch
        }
        return .matched
    }

    /// Normalizes text into lowercase alphanumeric words.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }

    /// True when `lhs` and `rhs` are equal or one insertion, deletion,
    /// substitution or adjacent transposition apart.
    static func withinOneEdit(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let a = Array(lhs)
        let b = Array(rhs)

        if a.count == b.count {
            var differences: [Int] = []
            for index in 0..<a.count where a[index] != b[index] {
                differences.append(index)
                if differences.count > 2 { return false }
            }
            if differences.count == 1 { return true }
            if differences.count == 2 {
                let first = differences[0]
                let second = differences[1]
                return second == first + 1 && a[first] == b[second] && a[second] == b[first]
            }
            return false
        }

        let shorter = a.count < b.count ? a : b
        let longer = a.count < b.count ? b : a
        guard longer.count - shorter.count == 1 else { return false }

        var shortIndex = 0
        var longIndex = 0
        var skipped = false
        while shortIndex < shorter.count, longIndex < longer.count {
            if shorter[shortIndex] == longer[longIndex] {
                shortIndex += 1
                longIndex += 1
            } else if skipped {
                return false
            } else {
                skipped = true
                longIndex += 1
            }
        }
        return true
    }
}
