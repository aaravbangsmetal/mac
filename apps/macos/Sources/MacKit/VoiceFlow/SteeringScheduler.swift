import Foundation

/// Decides when a growing partial transcript is worth sending as mid-flight
/// steering for a turn that is already running.
///
/// Sending every partial would flood the engine; never sending any would lose
/// the "actually, make it Tuesday" correction. An emit happens only when
/// enough new words have arrived (three by default) or the partial reaches
/// punctuation, at most once per `minIntervalMs`, and never for text that is
/// identical to the last emit.
public struct SteeringScheduler: Sendable {
    /// New words needed since the last emit to steer without punctuation.
    public var minNewWords: Int
    /// Minimum time between two emits.
    public var minIntervalMs: Double

    public private(set) var lastEmittedText: String?
    public private(set) var lastEmitMs: Double?

    private var lastOfferedText: String = ""
    private var emittedWordCount: Int = 0

    public init(minNewWords: Int = 3, minIntervalMs: Double = 250) {
        self.minNewWords = max(1, minNewWords)
        self.minIntervalMs = max(0, minIntervalMs)
    }

    /// Offers the latest partial at `nowMs`. Returns the sentence-so-far to
    /// steer with when the rules above allow an emit, otherwise nil.
    public mutating func offer(partial: String, nowMs: Double) -> String? {
        let text = Self.normalize(partial)
        guard !text.isEmpty else { return nil }
        lastOfferedText = text
        guard text != lastEmittedText else { return nil }

        let wordCount = Self.wordCount(in: text)
        let newWords = wordCount - emittedWordCount
        let punctuated = Self.endsWithPunctuation(text)
        guard newWords >= minNewWords || punctuated else { return nil }

        if let last = lastEmitMs, nowMs - last < minIntervalMs {
            return nil
        }

        lastEmittedText = text
        lastEmitMs = nowMs
        emittedWordCount = wordCount
        return text
    }

    /// Returns the text that still needs an emit, if any, and resets the
    /// scheduler for the next utterance.
    ///
    /// Call with the final transcript to check it, or with no argument to
    /// check whatever was last offered. A non-nil result means the caller
    /// never sent that text as steering.
    @discardableResult
    public mutating func finalize(partial: String? = nil) -> String? {
        let text: String
        if let partial {
            text = Self.normalize(partial)
        } else {
            text = lastOfferedText
        }
        defer { reset() }
        guard !text.isEmpty, text != lastEmittedText else { return nil }
        return text
    }

    public mutating func reset() {
        lastEmittedText = nil
        lastEmitMs = nil
        lastOfferedText = ""
        emittedWordCount = 0
    }

    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func wordCount(in text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    private static let closingCharacters: Set<Character> = ["\"", "'", "”", "’", ")", "]"]

    static func endsWithPunctuation(_ text: String) -> Bool {
        var candidate = text
        while let last = candidate.last, last.isWhitespace || closingCharacters.contains(last) {
            candidate.removeLast()
        }
        guard let last = candidate.last else { return false }
        return ".!?,;:…—–-".contains(last)
    }
}
