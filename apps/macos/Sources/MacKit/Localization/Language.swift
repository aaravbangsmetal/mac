import Foundation

/// The languages the app can show its interface in.
///
/// The raw value is a BCP 47 language tag, so it can be stored directly and
/// handed to the engine as the reply language when the user asks for the same
/// language everywhere.
public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case english = "en"
    case hindi = "hi"
    case spanish = "es"
    case french = "fr"
    case german = "de"
    case japanese = "ja"
    case chineseSimplified = "zh-Hans"
    case portugueseBrazil = "pt-BR"

    public var id: String { rawValue }

    /// The language's name written in that language, so a picker is readable
    /// whatever language is active right now.
    public var displayName: String {
        switch self {
        case .english: "English"
        case .hindi: "हिन्दी"
        case .spanish: "Español"
        case .french: "Français"
        case .german: "Deutsch"
        case .japanese: "日本語"
        case .chineseSimplified: "简体中文"
        case .portugueseBrazil: "Português (Brasil)"
        }
    }

    /// BCP 47 tag used for locales and for system formatters.
    public var localeIdentifier: String { rawValue }

    /// Whether the language is written right to left.
    ///
    /// No supported language is right to left yet. The property exists so
    /// layout code can branch on it once one is added.
    public var isRightToLeft: Bool { false }

    /// Picks the supported language closest to a system locale identifier.
    ///
    /// Region and script subtags are ignored, so `en-US`, `hi_IN`, `pt-BR`,
    /// `zh-Hans` and bare `pt` or `zh` all resolve. Unknown, empty or
    /// malformed identifiers fall back to English.
    public static func matching(localeIdentifier: String) -> AppLanguage {
        let normalized = localeIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        let primary = normalized.split(separator: "-").first.map(String.init) ?? ""
        switch primary {
        case "en":
            return .english
        case "hi":
            return .hindi
        case "es":
            return .spanish
        case "fr":
            return .french
        case "de":
            return .german
        case "ja":
            return .japanese
        case "zh":
            return .chineseSimplified
        case "pt":
            return .portugueseBrazil
        default:
            return .english
        }
    }
}
