import Foundation

/// One transcript revision produced by the voice layer.
///
/// `utteranceID` stays the same from the first partial through the final
/// boundary. `revision` increases for every emitted partial and once more for
/// the final, so the engine can discard stale revisions and ignore duplicate
/// finals. `stablePrefix` is the leading text that survived a later revision.
public struct VoiceTranscriptEvent: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case partial
        case final
    }

    public let utteranceID: String
    public let revision: Int
    public let kind: Kind
    public let text: String
    public let stablePrefix: String

    public init(
        utteranceID: String,
        revision: Int,
        kind: Kind,
        text: String,
        stablePrefix: String
    ) {
        self.utteranceID = utteranceID
        self.revision = revision
        self.kind = kind
        self.text = text
        self.stablePrefix = stablePrefix
    }

    public var isFinal: Bool { kind == .final }

    /// Additive fields for `user.partial` / `user.final` JSON messages.
    public var protocolFields: [String: Any] {
        [
            "utterance_id": utteranceID,
            "revision": revision,
            "stable_prefix": stablePrefix,
        ]
    }
}

/// Keeps partial transcript revisions stable.
///
/// The recognizer often revises the tail word or briefly shrinks a partial.
/// Emitting every wobble causes flickering previews and early instant
/// commands. This tracker emits:
/// - the first partial;
/// - a pure extension of the previous partial;
/// - a revision whose stable prefix grew;
/// - any revision that changed after `quietMs` of no transcript change.
///
/// Wild shrinks or tail rewrites without a pause are held back until the
/// recognizer settles. `revision` counts only emitted events.
public struct StablePartialTracker: Sendable {
    public var quietMs: Double
    public private(set) var latestInput: String = ""
    public private(set) var acceptedText: String = ""
    public private(set) var stablePrefix: String = ""
    public private(set) var revision: Int = 0
    private var lastInputChangeMs: Double?

    public init(quietMs: Double = 220) {
        self.quietMs = max(0, quietMs)
    }

    public var hasInput: Bool { !latestInput.isEmpty }

    public mutating func observe(_ raw: String, at timeMs: Double) -> VoiceTranscriptEvent? {
        let text = Self.normalize(raw)
        guard !text.isEmpty else { return nil }
        guard text != latestInput else { return nil }

        let previousText = latestInput
        let previousWords = Self.words(previousText)
        let newWords = Self.words(text)
        let quiet = lastInputChangeMs.map { timeMs - $0 >= quietMs } ?? true
        latestInput = text
        lastInputChangeMs = timeMs

        guard !previousWords.isEmpty else {
            stablePrefix = ""
            revision += 1
            acceptedText = text
            return Self.event(text: text, stablePrefix: stablePrefix, revision: revision)
        }

        let common = Self.commonPrefix(previousWords, newWords)
        let commonText = common.joined(separator: " ")
        let previousStableWords = Self.words(stablePrefix).count
        let pureExtension = newWords.count > previousWords.count && common.count == previousWords.count
        let stableGrew = common.count > previousStableWords && newWords.starts(with: common)

        if pureExtension || stableGrew {
            stablePrefix = commonText
            revision += 1
            acceptedText = text
            return Self.event(text: text, stablePrefix: stablePrefix, revision: revision)
        }

        if quiet {
            stablePrefix = commonText
            revision += 1
            acceptedText = text
            return Self.event(text: text, stablePrefix: stablePrefix, revision: revision)
        }

        return nil
    }

    public mutating func reset() {
        latestInput = ""
        acceptedText = ""
        stablePrefix = ""
        revision = 0
        lastInputChangeMs = nil
    }

    /// Emits a final event for `text` and resets partial tracking. Returns the
    /// next revision for the utterance.
    public mutating func finalRevision() -> Int {
        revision += 1
        acceptedText = ""
        return revision
    }

    private static func event(text: String, stablePrefix: String, revision: Int) -> VoiceTranscriptEvent {
        VoiceTranscriptEvent(
            utteranceID: "",
            revision: revision,
            kind: .partial,
            text: text,
            stablePrefix: stablePrefix
        )
    }

    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func words(_ text: String) -> [String] {
        normalize(text).split(separator: " ").map(String.init)
    }

    static func commonPrefix(_ lhs: [String], _ rhs: [String]) -> [String] {
        var prefix: [String] = []
        let limit = min(lhs.count, rhs.count)
        for index in 0..<limit where lhs[index] == rhs[index] {
            prefix.append(lhs[index])
        }
        return prefix
    }
}
