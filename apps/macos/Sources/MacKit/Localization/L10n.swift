import Foundation
import Observation

/// The app's one source of interface strings.
///
/// Views call `L10n.shared.t(.someKey)` (or `t(_:_:)` for format keys) inside
/// `body`. Because `language` is an observed stored property, any view that
/// reads it through `t` is redrawn when `setLanguage(_:)` changes it.
@MainActor
@Observable
public final class L10n {
    public static let shared = L10n()

    /// The interface preference. SettingsStore owns the reply-language key.
    public static let defaultsKey = "mac.interfaceLanguage"

    @ObservationIgnored private let defaults: UserDefaults

    /// The active interface language. Assigning a new value persists it; use
    /// `setLanguage(_:)` when you want the intent to be obvious at call sites.
    public var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            defaults.set(language.rawValue, forKey: Self.defaultsKey)
        }
    }

    /// Creates a store reading from and writing to `defaults`.
    ///
    /// An unknown or absent stored value falls back to English.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Self.defaultsKey),
           let stored = AppLanguage(rawValue: raw) {
            self.language = stored
        } else {
            self.language = .english
        }
    }

    /// Changes the interface language and saves the choice.
    public func setLanguage(_ language: AppLanguage) {
        self.language = language
    }

    /// Adopts a saved reply-language identifier as the interface language the
    /// first time Settings opens, before the user has picked an interface
    /// language. An existing interface preference is never overwritten.
    @discardableResult
    public func adoptLanguageIfUnset(fromReplyLanguage identifier: String) -> Bool {
        guard defaults.object(forKey: Self.defaultsKey) == nil else { return false }
        let matched = AppLanguage.matching(localeIdentifier: identifier)
        guard matched != language else { return false }
        setLanguage(matched)
        return true
    }

    /// The plain string for `key` in the current language.
    public func t(_ key: L10nKey) -> String {
        L10n.translation(for: key, language: language)
    }

    /// Formats the string for `key` with printf-style arguments (`%@`, `%d`).
    public func t(_ key: L10nKey, _ args: CVarArg...) -> String {
        t(key, arguments: args)
    }

    /// Formats the string for `key` with an array of printf-style arguments.
    ///
    /// With no arguments the raw translation is returned unchanged, so a
    /// format key can be inspected or displayed before its values exist.
    public func t(_ key: L10nKey, arguments: [CVarArg]) -> String {
        let format = t(key)
        guard !arguments.isEmpty else { return format }
        return String(format: format, locale: language.locale, arguments: arguments)
    }
}

// MARK: - Catalog lookup

public extension L10n {
    /// The translation for `key` in `language`, falling back to English and
    /// then to the key's own identifier.
    nonisolated static func translation(for key: L10nKey, language: AppLanguage) -> String {
        resolvedTranslation(for: key, language: language, tables: L10nTables.all)
    }

    /// Resolves a translation from an explicit table, applying the fallback
    /// order: requested language, then English, then the key identifier.
    /// Empty strings count as missing.
    nonisolated static func resolvedTranslation(
        for key: L10nKey,
        language: AppLanguage,
        tables: [AppLanguage: [L10nKey: String]]
    ) -> String {
        if let value = tables[language]?[key], !value.isEmpty {
            return value
        }
        if let fallback = tables[.english]?[key], !fallback.isEmpty {
            return fallback
        }
        return key.rawValue
    }

    /// Keys with no non-empty translation in `language`.
    nonisolated static func missingKeys(for language: AppLanguage) -> [L10nKey] {
        let table = L10nTables.all[language] ?? [:]
        return L10nKey.allCases.filter { key in
            (table[key] ?? "").isEmpty
        }
    }

    /// Keys whose printf-style specifiers differ from the English string.
    ///
    /// Specifiers are compared as multisets, so `%@` and `%d` counts and kinds
    /// must match even if a translation places them in a different order.
    nonisolated static func mismatchedFormatSpecifiers(for language: AppLanguage) -> [L10nKey] {
        guard let table = L10nTables.all[language],
              let english = L10nTables.all[.english] else {
            return Array(L10nKey.allCases)
        }
        return L10nKey.allCases.filter { key in
            let source = formatSpecifiers(in: english[key] ?? "").sorted()
            let translated = formatSpecifiers(in: table[key] ?? "").sorted()
            return source != translated
        }
    }

    /// The printf-style conversion tokens in `text`, in the order written.
    ///
    /// Understands `%%`, positional arguments, flags, width, precision and
    /// length modifiers. Used by the format checks; only `%@` and `%d` are
    /// expected in the catalog today.
    nonisolated static func formatSpecifiers(in text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        let flags = Set("-+0# ".unicodeScalars)
        let conversions = Set("@dDiuUxXoOfFeEgGaAcCsSp".unicodeScalars)
        let singleModifiers = Set("hlqLztj".unicodeScalars)
        var result: [String] = []
        var index = 0

        while index < scalars.count {
            guard scalars[index] == "%" else {
                index += 1
                continue
            }
            let start = index
            var cursor = index + 1
            guard cursor < scalars.count else { break }

            if scalars[cursor] == "%" {
                index = cursor + 1
                continue
            }

            // Optional positional argument, for example %1$@.
            let digitStart = cursor
            while cursor < scalars.count, isASCIIDigit(scalars[cursor]) {
                cursor += 1
            }
            if cursor > digitStart, cursor < scalars.count, scalars[cursor] == "$" {
                cursor += 1
            } else {
                cursor = digitStart
            }

            while cursor < scalars.count, flags.contains(scalars[cursor]) {
                cursor += 1
            }

            if cursor < scalars.count, scalars[cursor] == "*" {
                cursor += 1
            } else {
                while cursor < scalars.count, isASCIIDigit(scalars[cursor]) {
                    cursor += 1
                }
            }

            if cursor < scalars.count, scalars[cursor] == "." {
                cursor += 1
                if cursor < scalars.count, scalars[cursor] == "*" {
                    cursor += 1
                } else {
                    while cursor < scalars.count, isASCIIDigit(scalars[cursor]) {
                        cursor += 1
                    }
                }
            }

            if cursor + 1 < scalars.count,
               scalars[cursor] == "h", scalars[cursor + 1] == "h" {
                cursor += 2
            } else if cursor + 1 < scalars.count,
                      scalars[cursor] == "l", scalars[cursor + 1] == "l" {
                cursor += 2
            } else if cursor < scalars.count, singleModifiers.contains(scalars[cursor]) {
                cursor += 1
            }

            guard cursor < scalars.count, conversions.contains(scalars[cursor]) else {
                // A bare percent sign is not a conversion; skip it.
                index += 1
                continue
            }

            let end = cursor + 1
            result.append(String(String.UnicodeScalarView(scalars[start..<end])))
            index = end
        }

        return result
    }

    private nonisolated static func isASCIIDigit(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 48 && scalar.value <= 57
    }
}
