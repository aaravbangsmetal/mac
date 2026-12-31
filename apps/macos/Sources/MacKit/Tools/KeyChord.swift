import Carbon
import CoreGraphics
import Foundation

/// Keyboard modifiers in a form that is cheap to compare and test.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let shift = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let control = KeyModifiers(rawValue: 1 << 3)

    /// Core Graphics event flags for posting the chord.
    public var cgFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.command) { flags.insert(.maskCommand) }
        if contains(.shift) { flags.insert(.maskShift) }
        if contains(.option) { flags.insert(.maskAlternate) }
        if contains(.control) { flags.insert(.maskControl) }
        return flags
    }
}

/// A key plus modifiers, ready to post as a Core Graphics key event.
public struct KeyChord: Equatable, Sendable {
    public let keyCode: CGKeyCode
    public let modifiers: KeyModifiers

    public init(keyCode: CGKeyCode, modifiers: KeyModifiers = []) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

/// Parses strings like "cmd+s", "cmd+shift+k", "return" or "down" into a
/// `KeyChord`. Keys are US-layout virtual key codes. Pure and deterministic.
public enum KeyChordParser {
    private static let modifierTokens: [String: KeyModifiers] = [
        "cmd": .command, "command": .command, "⌘": .command,
        "shift": .shift, "⇧": .shift,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "⌃": .control,
    ]

    private static let namedKeys: [String: CGKeyCode] = [
        "return": 36, "enter": 36,
        "tab": 48,
        "space": 49, "spacebar": 49,
        "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "minus": 27, "equal": 24, "equals": 24, "plus": 24,
        "leftbracket": 33, "rightbracket": 30, "backslash": 42,
        "semicolon": 41, "quote": 39, "comma": 43, "period": 47, "slash": 44,
        "backtick": 50, "grave": 50,
    ]

    private static let characterKeys: [Character: CGKeyCode] = [
        "a": CGKeyCode(kVK_ANSI_A),
        "s": CGKeyCode(kVK_ANSI_S),
        "d": CGKeyCode(kVK_ANSI_D),
        "f": CGKeyCode(kVK_ANSI_F),
        "h": CGKeyCode(kVK_ANSI_H),
        "g": CGKeyCode(kVK_ANSI_G),
        "z": CGKeyCode(kVK_ANSI_Z),
        "x": CGKeyCode(kVK_ANSI_X),
        "c": CGKeyCode(kVK_ANSI_C),
        "v": CGKeyCode(kVK_ANSI_V),
        "b": CGKeyCode(kVK_ANSI_B),
        "q": CGKeyCode(kVK_ANSI_Q),
        "w": CGKeyCode(kVK_ANSI_W),
        "e": CGKeyCode(kVK_ANSI_E),
        "r": CGKeyCode(kVK_ANSI_R),
        "y": CGKeyCode(kVK_ANSI_Y),
        "t": CGKeyCode(kVK_ANSI_T),
        "o": CGKeyCode(kVK_ANSI_O),
        "u": CGKeyCode(kVK_ANSI_U),
        "i": CGKeyCode(kVK_ANSI_I),
        "p": CGKeyCode(kVK_ANSI_P),
        "l": CGKeyCode(kVK_ANSI_L),
        "j": CGKeyCode(kVK_ANSI_J),
        "k": CGKeyCode(kVK_ANSI_K),
        "n": CGKeyCode(kVK_ANSI_N),
        "m": CGKeyCode(kVK_ANSI_M),
        "1": CGKeyCode(kVK_ANSI_1),
        "2": CGKeyCode(kVK_ANSI_2),
        "3": CGKeyCode(kVK_ANSI_3),
        "4": CGKeyCode(kVK_ANSI_4),
        "5": CGKeyCode(kVK_ANSI_5),
        "6": CGKeyCode(kVK_ANSI_6),
        "7": CGKeyCode(kVK_ANSI_7),
        "8": CGKeyCode(kVK_ANSI_8),
        "9": CGKeyCode(kVK_ANSI_9),
        "0": CGKeyCode(kVK_ANSI_0),
        "-": CGKeyCode(kVK_ANSI_Minus),
        "=": CGKeyCode(kVK_ANSI_Equal),
        "[": CGKeyCode(kVK_ANSI_LeftBracket),
        "]": CGKeyCode(kVK_ANSI_RightBracket),
        "\\": CGKeyCode(kVK_ANSI_Backslash),
        ";": CGKeyCode(kVK_ANSI_Semicolon),
        "'": CGKeyCode(kVK_ANSI_Quote),
        ",": CGKeyCode(kVK_ANSI_Comma),
        ".": CGKeyCode(kVK_ANSI_Period),
        "/": CGKeyCode(kVK_ANSI_Slash),
        "`": CGKeyCode(kVK_ANSI_Grave),
    ]

    public static func parse(_ raw: String) -> KeyChord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var tokens = trimmed.split(separator: "+", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if trimmed == "+" {
            tokens = ["plus"]
        }
        guard !tokens.isEmpty else { return nil }

        var modifiers: KeyModifiers = []
        var keyToken: String?
        for token in tokens {
            let lower = token.lowercased()
            if let modifier = modifierTokens[lower] {
                modifiers.insert(modifier)
                continue
            }
            guard keyToken == nil else { return nil }
            keyToken = lower
        }
        guard let keyToken, let keyCode = keyCode(for: keyToken) else { return nil }
        return KeyChord(keyCode: keyCode, modifiers: modifiers)
    }

    public static func keyCode(for token: String) -> CGKeyCode? {
        let normalized = token.lowercased()
        if let named = namedKeys[normalized] { return named }
        let characters = Array(normalized)
        guard characters.count == 1, let character = characters.first else { return nil }
        return characterKeys[character]
    }
}
