import Foundation

public enum VoiceScrollDirection: String, Sendable, Equatable {
    case up
    case down
    case left
    case right
}

/// A short spoken command that can be handled locally, without a model call.
public enum InstantCommand: Equatable, Sendable, Hashable {
    case openApp(String)
    case stopListening
    case cancel
    case hideNotch
    case showNotch
    case scroll(direction: VoiceScrollDirection)
    case none
}

/// Deterministic local parser for short, unambiguous spoken commands.
///
/// It recognizes whole utterances only: stop/cancel phrases, notch
/// visibility, scrolling and "open/launch/start <app>". It never keeps a list
/// of installed apps — it returns the app name string for the caller to
/// resolve against the system. Anything that is not entirely made of
/// recognized command segments returns nil / an empty array, so ordinary
/// requests ("open the file and tell me what it says") still go to the
/// engine.
public enum InstantCommandRouter {
    public static func parse(_ text: String) -> InstantCommand? {
        parseSequence(text).first
    }

    /// Splits on commas, semicolons, "and" and "then" and parses every
    /// segment. Returns an empty array unless every non-empty segment is a
    /// recognized command.
    public static func parseSequence(_ text: String) -> [InstantCommand] {
        var commands: [InstantCommand] = []
        for rawSegment in splitSegments(text) {
            var tokens = tokenize(rawSegment)
            guard !tokens.isEmpty else { continue }
            // Stray connectors from "stop listening, and ..." splits.
            if tokens.count == 1, ["and", "then"].contains(tokens[0].lower) { continue }

            tokens = trimPoliteness(tokens)
            guard !tokens.isEmpty else { continue }
            guard let command = parseSingle(tokens) else { return [] }
            commands.append(command)
        }
        return commands
    }

    // MARK: - Tokens

    private struct Token {
        let text: String
        var lower: String { text.lowercased() }
    }

    private static func tokenize(_ text: String) -> [Token] {
        let trimSet = CharacterSet.alphanumerics.inverted
        return text.split(whereSeparator: { $0.isWhitespace }).compactMap { piece -> Token? in
            let trimmed = String(piece).trimmingCharacters(in: trimSet)
            guard !trimmed.isEmpty else { return nil }
            return Token(text: trimmed)
        }
    }

    private static func lowers(_ tokens: [Token]) -> [String] {
        tokens.map(\.lower)
    }

    // MARK: - Politeness

    private static let politeLeadIns: [[String]] = [
        ["please"], ["kindly"], ["just"], ["can", "you"], ["could", "you"],
        ["would", "you"], ["will", "you"], ["can", "you", "kindly"],
        ["could", "you", "kindly"], ["would", "you", "kindly"],
        ["would", "you", "mind"], ["do", "you", "mind"],
        ["i", "want", "you", "to"], ["i", "need", "you", "to"],
        ["go", "ahead", "and"],
    ]

    private static let politeTail: [[String]] = [
        ["please"], ["for", "me"], ["right", "now"], ["now"],
        ["thank", "you"], ["thanks"], ["real", "quick"], ["quickly"],
        ["asap"], ["if", "you", "can"], ["when", "you", "can"],
    ]

    private static func stripLeading(_ sequences: [[String]], from tokens: inout [Token]) -> Bool {
        let words = lowers(tokens)
        for sequence in sequences where !sequence.isEmpty {
            guard words.count >= sequence.count else { continue }
            if Array(words.prefix(sequence.count)) == sequence {
                tokens.removeFirst(sequence.count)
                return true
            }
        }
        return false
    }

    private static func stripTrailing(_ sequences: [[String]], from tokens: inout [Token]) -> Bool {
        let words = lowers(tokens)
        for sequence in sequences where !sequence.isEmpty {
            guard words.count >= sequence.count else { continue }
            if Array(words.suffix(sequence.count)) == sequence {
                tokens.removeLast(sequence.count)
                return true
            }
        }
        return false
    }

    private static func trimPoliteness(_ tokens: [Token]) -> [Token] {
        var result = tokens
        var changed = true
        while changed, !result.isEmpty {
            changed = false
            if stripLeading(politeLeadIns, from: &result) { changed = true }
            if stripTrailing(politeTail, from: &result) { changed = true }
        }
        return result
    }

    // MARK: - Segmentation

    private static let segmentPattern =
        "(?:\\s*[,;]\\s*(?:(?:and|then)\\s+)*"
        + "|\\s+(?:and|then)(?:\\s+(?:and|then))*\\s+"
        + "|\\s+(?:and|then)\\s*$)"

    private static func splitSegments(_ text: String) -> [String] {
        let marker = "\u{1F}"
        let marked = text.replacingOccurrences(
            of: segmentPattern,
            with: marker,
            options: [.regularExpression, .caseInsensitive]
        )
        return marked.components(separatedBy: marker)
    }

    // MARK: - Command phrases

    private static let stopPhrases: Set<String> = [
        "stop", "stop listening", "stop listening to me", "stop listening right now",
        "stop the session", "end the session", "end listening", "stop session",
        "quit listening", "that is enough", "that's enough",
    ]

    private static let cancelPhrases: Set<String> = [
        "cancel", "cancel that", "cancel it", "cancel this", "never mind",
        "nevermind", "forget it", "forget that", "forget about it", "abort",
        "stop it", "stop that", "scratch that", "disregard that", "ignore that",
    ]

    private static let nonePhrases: Set<String> = [
        "nothing", "do nothing", "no action", "as you were", "stand by",
    ]

    private static let hideNotchPhrases: Set<String> = [
        "hide the notch", "hide notch", "hide the pill", "hide pill",
        "hide my notch", "collapse the notch", "collapse notch",
        "shrink the notch", "shrink notch", "minimize the notch",
        "minimize notch", "tuck the notch", "tuck notch",
    ]

    private static let showNotchPhrases: Set<String> = [
        "show the notch", "show notch", "show the pill", "show pill",
        "show my notch", "expand the notch", "expand notch",
        "restore the notch", "restore notch", "open the notch",
        "bring back the notch", "unhide the notch",
    ]

    private static func parseSingle(_ tokens: [Token]) -> InstantCommand? {
        let words = lowers(tokens)
        let joined = words.joined(separator: " ")
        if stopPhrases.contains(joined) { return .stopListening }
        if cancelPhrases.contains(joined) { return .cancel }
        if nonePhrases.contains(joined) { return InstantCommand.none }
        if hideNotchPhrases.contains(joined) { return .hideNotch }
        if showNotchPhrases.contains(joined) { return .showNotch }
        if let direction = parseScroll(words) { return .scroll(direction: direction) }
        if let name = parseOpenApp(tokens) { return .openApp(name) }
        return nil
    }

    // MARK: - Scroll

    private static let scrollDirections: [String: VoiceScrollDirection] = [
        "up": .up, "top": .up, "upward": .up, "upwards": .up, "less": .up,
        "down": .down, "bottom": .down, "downward": .down, "downwards": .down,
        "more": .down, "further": .down, "forward": .down,
        "left": .left, "leftward": .left, "leftwards": .left,
        "right": .right, "rightward": .right, "rightwards": .right,
    ]

    private static let scrollFillers: Set<String> = [
        "to", "the", "a", "an", "all", "way", "bit", "little", "slightly",
        "some", "page", "screen", "this", "it", "on", "for", "me", "of",
        "at", "my", "now", "please", "back", "around", "view",
    ]

    /// "scroll up/down/left/right", "page up/down", "scroll to the top",
    /// "scroll more/further" (continues downward), "scroll less" (upward) and
    /// filler variations. Returns nil if any word is neither filler nor a
    /// direction.
    private static func parseScroll(_ words: [String]) -> VoiceScrollDirection? {
        guard let first = words.first, first == "scroll" || first == "page" else { return nil }
        let rest = words.dropFirst()
        guard !rest.isEmpty else { return nil }

        var direction: VoiceScrollDirection?
        for word in rest {
            if let found = scrollDirections[word] {
                if direction == nil { direction = found }
                continue
            }
            if scrollFillers.contains(word) { continue }
            return nil
        }
        return direction
    }

    // MARK: - Open app

    private static let openVerbs: Set<String> = ["open", "launch", "start"]

    /// Words that mark a phrase as a request about an object rather than the
    /// name of an app. This is grammar, not a catalog: no installed app is
    /// listed here, and the parsed name is returned as plain text.
    private static let nonNameWords: Set<String> = [
        "a", "an", "the", "it", "this", "that", "these", "those", "them",
        "something", "anything", "nothing", "thing", "things", "stuff",
        "file", "files", "folder", "folders", "document", "documents",
        "window", "windows", "tab", "tabs", "link", "links", "url", "urls",
        "website", "websites", "webpage", "webpages", "page", "pages",
        "menu", "menus", "one", "ones", "some", "any", "more", "less",
        "to", "of", "for", "with", "in", "on", "at", "from", "by", "about",
        "and", "or", "but", "then", "because", "so", "if", "when", "where",
        "what", "which", "who", "why", "how", "say", "says", "said", "tell",
        "write", "type", "click", "press", "find", "search", "read", "show",
        "give", "make", "check", "see", "look", "let", "is", "are", "was",
        "were", "do", "does", "did", "can", "could", "would", "should",
        "will", "please", "now",
    ]

    private static let nameLeadStrips: Set<String> = ["the", "a", "an", "up"]
    private static let nameTailStrips: Set<String> = ["app", "application"]

    private static func parseOpenApp(_ tokens: [Token]) -> String? {
        guard let verb = tokens.first?.lower, openVerbs.contains(verb) else { return nil }
        var name = Array(tokens.dropFirst())

        var changed = true
        while changed, !name.isEmpty {
            changed = false
            while let last = name.last, nameTailStrips.contains(last.lower), name.count > 1 {
                name.removeLast()
                changed = true
            }
            if stripTrailing(politeTail, from: &name) { changed = true }
            if let first = name.first, nameLeadStrips.contains(first.lower), name.count > 1 {
                name.removeFirst()
                changed = true
            }
        }

        guard !name.isEmpty, name.count <= 6 else { return nil }
        let words = lowers(name)
        if words.count == 1, words[0] == "app" || words[0] == "application" { return nil }
        for word in words where nonNameWords.contains(word) {
            return nil
        }
        // A single pronoun or determiner left over ("open it", "open that")
        // never names an app.
        return words.joined(separator: " ").isEmpty ? nil : name.map(\.text).joined(separator: " ")
    }
}
