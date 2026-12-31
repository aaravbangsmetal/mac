import Foundation

/// Direct local voice controls that do not need the engine or wake phrase.
public enum VoiceStopControl: Equatable, Sendable {
    case stopSpeaking
    case stopListening
}

/// Recognizes short whole-utterance stop phrases, including even while the
/// assistant is speaking. Whole-utterance matching keeps ordinary requests
/// such as "quiet the fan" out of local controls.
public enum StopControlRouter {
    private static let stopSpeakingPhrases: Set<String> = [
        "stop talking", "stop speaking", "quiet", "be quiet", "shush", "hush",
        "silence", "enough talking", "stop talking to me", "stop speaking to me",
        "shut up", "be silent", "quiet down", "stop the speech", "stop reading",
    ]

    private static let trailingFillers: Set<String> = [
        "now", "please", "mac", "right", "thanks", "thank", "you",
    ]

    public static func parse(_ text: String) -> VoiceStopControl? {
        let words = normalizedWords(text)
        guard !words.isEmpty else { return nil }
        var trimmed = words
        while let last = trimmed.last, trailingFillers.contains(last), trimmed.count > 1 {
            trimmed.removeLast()
        }
        let joined = trimmed.joined(separator: " ")

        if stopSpeakingPhrases.contains(joined) {
            return .stopSpeaking
        }
        // Stop listening uses the exact instant-command grammar so the two
        // parsers cannot drift apart.
        let sequence = InstantCommandRouter.parseSequence(text)
        if sequence.count == 1, sequence.first == .stopListening {
            return .stopListening
        }
        return nil
    }

    static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }
}
