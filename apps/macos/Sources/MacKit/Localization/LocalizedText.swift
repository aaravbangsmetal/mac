import Foundation
import SwiftUI

public extension AppLanguage {
    /// Locale for dates, numbers and formatted strings in this language.
    var locale: Locale { Locale(identifier: localeIdentifier) }
}

/// Formats numbers and dates for an interface language.
///
/// Use these instead of hardcoding separators or date patterns, and instead
/// of baking preformatted values into translated strings.
public enum LocalizedFormat {
    /// A decimal number in `language`.
    public static func number(_ value: Double, language: AppLanguage) -> String {
        let formatter = NumberFormatter()
        formatter.locale = language.locale
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// A decimal number in the current interface language.
    @MainActor
    public static func number(_ value: Double) -> String {
        number(value, language: L10n.shared.language)
    }

    /// A date in `language` with the given date style and no time.
    public static func date(
        _ date: Date,
        style: DateFormatter.Style = .medium,
        language: AppLanguage
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = language.locale
        formatter.dateStyle = style
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    /// A date in the current interface language with the given date style.
    @MainActor
    public static func date(
        _ date: Date,
        style: DateFormatter.Style = .medium
    ) -> String {
        Self.date(date, style: style, language: L10n.shared.language)
    }
}

/// A `Text` that resolves an `L10nKey` in the current language.
///
/// Reading the string inside `body` observes `L10n.shared.language`, so the
/// text updates in place when the language changes.
public struct LocalizedText: View {
    private let key: L10nKey

    public init(_ key: L10nKey) {
        self.key = key
    }

    public var body: some View {
        Text(L10n.shared.t(key))
    }
}
