import Foundation
import MacKit

/// Checks for the localization catalog, language resolution and formatting.
/// No UI and no network.
enum LocalizationChecks {
    @MainActor
    static func register() {
        let languages = AppLanguage.allCases

        check("l10n.catalog.keys-present") {
            try expect(L10nKey.allCases.count >= 90, "expected at least 90 keys, found \(L10nKey.allCases.count)")
            let rawValues = L10nKey.allCases.map(\.rawValue)
            try expectEqual(Set(rawValues).count, rawValues.count, "key raw values must be unique")

            for language in languages {
                let missing = L10n.missingKeys(for: language)
                try expect(
                    missing.isEmpty,
                    "\(language.rawValue): missing keys \(missing.map(\.rawValue).joined(separator: ", "))"
                )
                for key in L10nKey.allCases {
                    let value = L10n.translation(for: key, language: language)
                    try expect(!value.isEmpty, "\(language.rawValue).\(key.rawValue) is empty")
                    try expect(
                        value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                        "\(language.rawValue).\(key.rawValue) has surrounding whitespace"
                    )
                    try expect(
                        !value.contains("\n") && !value.contains("\r"),
                        "\(language.rawValue).\(key.rawValue) contains a line break"
                    )
                }
            }
        }

        check("l10n.catalog.format-specifiers-match-english") {
            for language in languages {
                let mismatched = L10n.mismatchedFormatSpecifiers(for: language)
                try expect(
                    mismatched.isEmpty,
                    "\(language.rawValue): mismatched specifiers in \(mismatched.map(\.rawValue).joined(separator: ", "))"
                )
            }
        }

        check("l10n.catalog.format-specifier-extraction") {
            try expectEqual(L10n.formatSpecifiers(in: "Step %d"), ["%d"], "integer specifier")
            try expectEqual(L10n.formatSpecifiers(in: "Version %@"), ["%@"], "object specifier")
            try expectEqual(L10n.formatSpecifiers(in: "第 %d 步"), ["%d"], "specifier inside CJK text")
            try expectEqual(L10n.formatSpecifiers(in: "100%% done"), [], "escaped percent is ignored")
            try expectEqual(L10n.formatSpecifiers(in: "no placeholders"), [], "plain text has none")
            try expectEqual(L10n.formatSpecifiers(in: "trailing %"), [], "trailing percent is ignored")
            try expectEqual(
                Set(L10n.formatSpecifiers(in: "%1$@ has %02d items")),
                Set(["%1$@", "%02d"]),
                "positional and padded specifiers"
            )
        }

        check("l10n.language-matching") {
            try expectEqual(AppLanguage.matching(localeIdentifier: "en-US"), .english, "en-US")
            try expectEqual(AppLanguage.matching(localeIdentifier: "hi_IN"), .hindi, "hi_IN")
            try expectEqual(AppLanguage.matching(localeIdentifier: "pt-BR"), .portugueseBrazil, "pt-BR")
            try expectEqual(AppLanguage.matching(localeIdentifier: "pt"), .portugueseBrazil, "pt")
            try expectEqual(AppLanguage.matching(localeIdentifier: "pt-PT"), .portugueseBrazil, "pt-PT")
            try expectEqual(AppLanguage.matching(localeIdentifier: "zh-Hans"), .chineseSimplified, "zh-Hans")
            try expectEqual(AppLanguage.matching(localeIdentifier: "zh"), .chineseSimplified, "zh")
            try expectEqual(AppLanguage.matching(localeIdentifier: "zh-Hans-CN"), .chineseSimplified, "zh-Hans-CN")
            try expectEqual(AppLanguage.matching(localeIdentifier: "es-419"), .spanish, "es-419")
            try expectEqual(AppLanguage.matching(localeIdentifier: "fr-CA"), .french, "fr-CA")
            try expectEqual(AppLanguage.matching(localeIdentifier: "de-AT"), .german, "de-AT")
            try expectEqual(AppLanguage.matching(localeIdentifier: "ja_JP"), .japanese, "ja_JP")
            try expectEqual(AppLanguage.matching(localeIdentifier: " EN_gb "), .english, "whitespace and case")
            try expectEqual(AppLanguage.matching(localeIdentifier: "xx-YY"), .english, "unknown language")
            try expectEqual(AppLanguage.matching(localeIdentifier: "es-"), .spanish, "trailing separator")
            try expectEqual(AppLanguage.matching(localeIdentifier: ""), .english, "empty identifier")
        }

        check("l10n.language-metadata") {
            let expectedNames: [AppLanguage: String] = [
                .english: "English",
                .hindi: "हिन्दी",
                .spanish: "Español",
                .french: "Français",
                .german: "Deutsch",
                .japanese: "日本語",
                .chineseSimplified: "简体中文",
                .portugueseBrazil: "Português (Brasil)",
            ]
            try expectEqual(languages.count, expectedNames.count, "language count")
            var seenNames: Set<String> = []
            for language in languages {
                let name = language.displayName
                try expect(!name.isEmpty, "\(language.rawValue) has an empty display name")
                try expect(seenNames.insert(name).inserted, "duplicate display name \(name)")
                try expectEqual(name, expectedNames[language], "display name for \(language.rawValue)")
                try expectEqual(language.localeIdentifier, language.rawValue, "locale identifier for \(language.rawValue)")
                try expect(!language.isRightToLeft, "\(language.rawValue) is expected to be left to right")
                try expectEqual(language.id, language.rawValue, "id for \(language.rawValue)")
            }
            try expectEqual(AppLanguage(rawValue: "pt-BR"), .portugueseBrazil, "portuguese raw value")
            try expectEqual(AppLanguage(rawValue: "zh-Hans"), .chineseSimplified, "chinese raw value")
            try expectEqual(AppLanguage(rawValue: "fr-CA"), nil, "unknown raw value")
            try expectEqual(
                AppLanguage.allCases.map(\.localeIdentifier),
                ["en", "hi", "es", "fr", "de", "ja", "zh-Hans", "pt-BR"],
                "language order"
            )
        }

        check("l10n.persistence-and-set-language") {
            let suite = "mac.l10n.checks.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                throw CheckFailure("could not create defaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suite) }

            let l10n = L10n(defaults: defaults)
            try expectEqual(l10n.language, .english, "fresh defaults default to English")
            try expectEqual(l10n.t(.actionCancel), "Cancel", "English string")

            l10n.setLanguage(.french)
            try expectEqual(l10n.language, .french, "setLanguage updates language")
            try expectEqual(defaults.string(forKey: L10n.defaultsKey), "fr", "setLanguage persists the raw value")
            try expectEqual(l10n.t(.actionCancel), "Annuler", "French string after switching")

            let reloaded = L10n(defaults: defaults)
            try expectEqual(reloaded.language, .french, "a new instance reads the stored language")
            try expectEqual(reloaded.t(.actionCancel), "Annuler", "reloaded instance translates in French")

            l10n.language = .german
            try expectEqual(defaults.string(forKey: L10n.defaultsKey), "de", "assigning language also persists")

            defaults.set("not-a-language", forKey: L10n.defaultsKey)
            try expectEqual(L10n(defaults: defaults).language, .english, "invalid stored value falls back to English")

            defaults.set(AppLanguage.japanese.rawValue, forKey: L10n.defaultsKey)
            try expectEqual(L10n(defaults: defaults).language, .japanese, "valid stored value is loaded")
        }

        check("l10n.adopt-language-if-unset") {
            let suite = "mac.l10n.adopt.checks.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                throw CheckFailure("could not create defaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suite) }

            let l10n = L10n(defaults: defaults)
            try expect(l10n.adoptLanguageIfUnset(fromReplyLanguage: "fr-CA"), "unset interface adopts a matching language")
            try expectEqual(l10n.language, .french, "matched language")
            try expectEqual(defaults.string(forKey: L10n.defaultsKey), "fr", "adopted language persists")
            try expect(!l10n.adoptLanguageIfUnset(fromReplyLanguage: "de"), "already stored interface is kept")
            try expectEqual(l10n.language, .french, "existing interface language unchanged")

            defaults.set("en", forKey: L10n.defaultsKey)
            let explicit = L10n(defaults: defaults)
            try expect(!explicit.adoptLanguageIfUnset(fromReplyLanguage: "de"), "explicit English is not overwritten")
            try expectEqual(explicit.language, .english, "explicit English stays")
        }

        check("l10n.interface-and-reply-language-are-independent") {
            let suite = "mac.l10n.checks.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                throw CheckFailure("could not create defaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suite) }

            defaults.set("it", forKey: SettingsDefaultsKey.language)
            let secrets = FakeSecretStore()
            let store = SettingsStore(defaults: defaults, secrets: secrets)
            let l10n = L10n(defaults: defaults)
            try expectEqual(l10n.language, .english, "a saved reply preference leaves the interface at its default")
            try expectEqual(store.language, "it", "existing reply preferences still load")
            try expectEqual(l10n.t(.settingsInterfaceLanguage), "Interface language", "initial picker label")

            var saves = 0
            store.onChange = { saves += 1 }
            l10n.language = .french
            try expectEqual(l10n.t(.settingsInterfaceLanguage), "Langue de l’interface", "interface picker label updates")
            try expectEqual(l10n.t(.settingsReplyLanguage), "Langue des réponses", "reply picker label updates")
            try expectEqual(saves, 0, "changing the interface does not save provider settings")
            try expectEqual(defaults.string(forKey: SettingsDefaultsKey.language), "it", "persisted reply language is preserved")
            try expectEqual(store.configureMessage()["language"] as? String, "it", "engine receives the reply language")

            store.language = "de"
            store.save()
            let reloaded = SettingsStore(defaults: defaults, secrets: secrets)
            try expectEqual(reloaded.configureMessage()["language"] as? String, "de", "reply language still saves and configures")
            try expectEqual(L10n(defaults: defaults).language, .french, "interface preference survives saving reply language")
        }

        check("l10n.formatting-with-arguments") {
            let suite = "mac.l10n.checks.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                throw CheckFailure("could not create defaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suite) }
            let l10n = L10n(defaults: defaults)

            l10n.setLanguage(.english)
            try expectEqual(l10n.t(.stepProgress, 3), "Step 3", "English integer formatting")
            try expectEqual(l10n.t(.aboutVersion, "1.2.3"), "Version 1.2.3", "English object formatting")
            try expectEqual(l10n.t(.stepProgress, arguments: [7]), "Step 7", "arguments array overload")
            try expectEqual(l10n.t(.stepProgress), "Step %d", "no arguments leaves the format untouched")

            l10n.setLanguage(.french)
            try expectEqual(l10n.t(.stepProgress, 4), "Étape 4", "French integer formatting")
            try expectEqual(l10n.t(.aboutVersion, "2.0"), "Version 2.0", "French object formatting")

            l10n.setLanguage(.german)
            try expectEqual(l10n.t(.stepProgress, 5), "Schritt 5", "German integer formatting")

            l10n.setLanguage(.japanese)
            try expectEqual(l10n.t(.aboutVersion, "3.1"), "バージョン 3.1", "Japanese object formatting")

            l10n.setLanguage(.chineseSimplified)
            try expectEqual(l10n.t(.stepProgress, 2), "第 2 步", "Chinese integer formatting")

            l10n.setLanguage(.spanish)
            try expectEqual(l10n.t(.stepProgress, 6), "Paso 6", "Spanish integer formatting")

            l10n.setLanguage(.portugueseBrazil)
            try expectEqual(l10n.t(.aboutVersion, "4.0"), "Versão 4.0", "Portuguese object formatting")

            l10n.setLanguage(.hindi)
            try expectEqual(l10n.t(.stepProgress, 8), "चरण 8", "Hindi integer formatting")

            try expectEqual(L10n.shared.t(.appName), "Mac", "shared instance resolves the app name")
        }

        check("l10n.fallback-to-english") {
            let partial: [AppLanguage: [L10nKey: String]] = [
                .english: [.actionCancel: "Cancel", .actionStop: "Stop"],
                .french: [.actionCancel: "Annuler", .actionStop: ""],
            ]
            try expectEqual(
                L10n.resolvedTranslation(for: .actionCancel, language: .french, tables: partial),
                "Annuler",
                "a translated value wins"
            )
            try expectEqual(
                L10n.resolvedTranslation(for: .actionStop, language: .french, tables: partial),
                "Stop",
                "an empty translation falls back to English"
            )
            try expectEqual(
                L10n.resolvedTranslation(for: .actionCancel, language: .german, tables: partial),
                "Cancel",
                "a missing language table falls back to English"
            )
            try expectEqual(
                L10n.resolvedTranslation(for: .actionSave, language: .french, tables: partial),
                "actionSave",
                "a key missing everywhere falls back to its identifier"
            )
            try expectEqual(
                L10n.resolvedTranslation(for: .actionSave, language: .english, tables: [:]),
                "actionSave",
                "empty tables fall back to the key identifier"
            )

            // Every language resolves through the full catalog, including
            // the fallback path for a key missing from English.
            for language in languages {
                try expectEqual(
                    L10n.translation(for: .appName, language: language),
                    "Mac",
                    "catalog lookup for \(language.rawValue)"
                )
            }
        }

        check("l10n.localized-format") {
            try expect(!LocalizedFormat.number(1234.5, language: .english).isEmpty, "English number")
            try expect(!LocalizedFormat.number(1234.5, language: .german).isEmpty, "German number")
            try expectEqual(LocalizedFormat.number(42, language: .english), "42", "plain integer has no grouping")
            try expect(!LocalizedFormat.date(Date(timeIntervalSince1970: 0), language: .japanese).isEmpty, "Japanese date")
        }
    }
}
