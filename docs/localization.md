# Localization

Mac's interface strings live in one Swift catalog under `apps/macos/Sources/MacKit/Localization/`. There are no `.xcstrings` files or resource bundles: the app builds its own tables, and a check fails CI if any language is incomplete.

## Supported languages

| Language | Raw value / locale | Display name | Direction |
|---|---|---|---|
| English | `en` | English | LTR |
| Hindi | `hi` | हिन्दी | LTR |
| Spanish | `es` | Español | LTR |
| French | `fr` | Français | LTR |
| German | `de` | Deutsch | LTR |
| Japanese | `ja` | 日本語 | LTR |
| Simplified Chinese | `zh-Hans` | 简体中文 | LTR |
| Portuguese (Brazil) | `pt-BR` | Português (Brasil) | LTR |

`AppLanguage` (`Language.swift`) is the single list. Its raw value is a BCP 47 tag used both as the stored preference and as the locale identifier. `isRightToLeft` is `false` everywhere today; the property exists so layout code can branch on it when the first right-to-left language is added.

`AppLanguage.matching(localeIdentifier:)` picks the closest supported language for a system locale: case, region and script subtags are ignored (`en-US`, `hi_IN`, `pt-BR`, `pt-PT`, `zh-Hans-CN` all resolve), and an unknown, empty or malformed identifier falls back to English. Use it to map `SettingsStore.language` (which is a locale string such as `"en"` or `"pt-BR"`) or `Locale.current.identifier` to an `AppLanguage`.

## Files

| File | Contents |
|---|---|
| `Language.swift` | `AppLanguage`: cases, in-language display names, locale identifier, direction, `matching(localeIdentifier:)`. |
| `Strings.swift` | `L10nKey` (every user-facing string) and the internal `L10nTables` dictionaries, one per language. |
| `L10n.swift` | `L10n`, the `@MainActor @Observable` store: `shared`, persisted `language`, `t(_:)`, `t(_:_:)`, `t(_:arguments:)`, and catalog audit helpers. |
| `LocalizedText.swift` | `AppLanguage.locale`, `LocalizedFormat` for numbers and dates, and the `LocalizedText` SwiftUI view. |

## Using strings

```swift
import MacKit

// Plain string
Text(L10n.shared.t(.phaseListening))
Button(L10n.shared.t(.actionStop)) { ... }

// Or a Text that observes the language for you
LocalizedText(.onboardingReadyTitle)

// Format keys
Text(L10n.shared.t(.stepProgress, 3))          // "Step 3"
Text(L10n.shared.t(.aboutVersion, "1.2.3"))    // "Version 1.2.3"
L10n.shared.t(.stepProgress, arguments: [3])   // same, array form

// Numbers and dates use the active language's locale, not the system's
Text(LocalizedFormat.number(1234.5))
Text(LocalizedFormat.date(Date()))
```

`L10n` is `@MainActor`, so all calls happen on the main actor like the rest of the UI. `L10n.shared.t(_:)` only reads memory; nothing blocks.

### Changing the language and observation

`L10n` is `@Observable`. `language` is a tracked stored property, so a SwiftUI view that reads `L10n.shared.t(...)` or `L10n.shared.language` inside `body` is redrawn automatically when the language changes. No `@AppStorage`, environment key or manual notification is needed. A settings picker can bind directly:

```swift
Picker(L10n.shared.t(.settingsLanguage), selection: Binding(
    get: { L10n.shared.language },
    set: { L10n.shared.setLanguage($0) }
)) {
    ForEach(AppLanguage.allCases) { language in
        Text(language.displayName).tag(language)
    }
}
```

`setLanguage(_:)` (or assigning `language`) writes the raw value to `UserDefaults` under `mac.language`. On launch `L10n` reads that key and falls back to English when it is absent or unrecognised. `init(defaults:)` accepts an injected `UserDefaults` so checks never touch the real preference.

The interface language and the model's reply language are separate settings. The picker above changes the interface; if the product also wants replies in the same language, write `language.rawValue` to `ProviderSettings.language` / the engine `configure` message. `SettingsStore.language` should be read into `AppLanguage` with `AppLanguage.matching(localeIdentifier:)` and never compared as a hardcoded list of UI languages.

### Fallback policy

Every lookup resolves in this order:

1. the requested language's table, if it has a non-empty value for the key;
2. the English table, if it has a non-empty value;
3. the key's raw value (for example `actionStop`), which is visible in checks but should never appear in a shipped UI.

Empty strings count as missing. The shipped catalog has a value for every key in every language, so the fallback exists for new languages and keys added in one place first. `L10n.resolvedTranslation(for:language:tables:)` exposes the same resolution over an explicit table so checks can exercise the fallback branches.

## Key naming

- `L10nKey` raw values are the Swift case names in lower camel case, grouped by area and prefixed with it: `app…`, `phase…`, `action…`, `step…`, `error…`, `menu…`, `settingsTab…`, `settings…`, `permission…`, `about…`, `onboarding…`, `voice…`, `notice…`.
- The prefix makes keys sortable by screen and greppable from a literal in UI code. The raw value is also what appears in check failures and logs, so treat it as a stable identifier; rename only with its call sites.
- Labels, buttons and menu items are short and have no trailing period. Full sentences, descriptions and summaries end with their language's full stop (`।` for Hindi, `。` for Japanese and Chinese).
- Menu items that open a window or panel end with an ellipsis (`…`, U+2026), not three dots.
- Use typographic quotes in prose (`“ ”`, `« »`, `„ “`, `「 」` as each language prefers).
- `Mac`, the wake phrase `Hey Mac`, and shortcut glyphs such as `⌃⌥` are product terms and stay as written inside every translation. Do not translate the wake phrase: speech recognition matches it literally.
- Do not translate dynamic content: app names, window titles read from the system, model or provider names, transcripts, typed text and model replies.

### Placeholders

Translations may use printf-style placeholders, and only these two today:

- `%@` for a string,
- `%d` for an integer.

A translation must contain the same multiset of placeholders as the English string. Translators may move them anywhere in the sentence and add words around them, but must not add, drop or change a placeholder. `L10n.mismatchedFormatSpecifiers(for:)` compares them and the checks fail on any difference. `String(format:locale:arguments:)` applies the active language's locale.

For numbers and dates, prefer passing already-localized text into `%@` or formatting with `LocalizedFormat` rather than hardcoding separators, decimal points or date patterns into a translation. There is no plural-rule engine yet: when a string needs singular and plural forms, add explicit keys (for example `stepProgressOne` and `stepProgressOther` would need an explicit selection helper) rather than embedding a slash construction.

## Adding or changing a string

1. Add a case to `L10nKey` in `Strings.swift` under the right area comment.
2. Add the English value to `L10nTables.english`.
3. Add the translation to every other table in `Strings.swift` (the compiler will not force this; the checks will).
4. Run the localization checks (`LocalizationChecks.register()` is called from `mac-app-test`). `l10n.catalog.keys-present` and `l10n.catalog.format-specifiers-match-english` list every missing or mismatched key.

## Adding a language

1. Add a case to `AppLanguage` in `Language.swift` with its BCP 47 tag as raw value.
2. Fill in `displayName` in that language, and set `isRightToLeft` if needed.
3. Add the matching `case "xx": return .xx` branch in `matching(localeIdentifier:)` if the language has a new primary code.
4. Add a `[L10nKey: String]` table in `Strings.swift`, register it in `L10nTables.all`, and translate every key.
5. Add the exact display name to the expected list in `l10n.language-metadata` in `LocalizationChecks.swift`, and add a formatting example if the language has unusual number formatting.
6. Update the table at the top of this document.
7. Run the checks. They iterate `AppLanguage.allCases`, so a new language is audited automatically. For a right-to-left language, also audit layouts for leading/trailing assumptions and mirror chevrons and disclosure indicators; `LocalizedText` and SwiftUI text alignment already follow the locale once the app's layout direction is set.

## Auditing helpers

On `L10n` (all `nonisolated` and safe to call from checks):

- `missingKeys(for:)` returns keys with no non-empty translation in a language.
- `mismatchedFormatSpecifiers(for:)` returns keys whose placeholder multiset differs from English.
- `formatSpecifiers(in:)` extracts printf-style conversion tokens from a string, ignoring `%%`.
- `translation(for:language:)` returns the resolved string for one key.
- `resolvedTranslation(for:language:tables:)` applies the fallback order to an explicit table.

## Checks

`apps/macos/Sources/MacAppTest/LocalizationChecks.swift` registers these checks with `CheckRunner`:

- `l10n.catalog.keys-present` — every key has a non-empty, single-line, trimmed translation in every language, including English; there are no missing keys.
- `l10n.catalog.format-specifiers-match-english` — placeholder counts and kinds match English for every key and language.
- `l10n.catalog.format-specifier-extraction` — the placeholder scanner handles `%@`, `%d`, `%%`, positional and padded specifiers.
- `l10n.language-matching` — `matching(localeIdentifier:)` maps the supported regional codes and falls back to English for unknown identifiers.
- `l10n.language-metadata` — display names, locale identifiers, direction and order.
- `l10n.persistence-and-set-language` — default English, `setLanguage` and direct assignment persist through an injected temporary `UserDefaults` suite, reloading restores the language, and an invalid stored value falls back to English.
- `l10n.formatting-with-arguments` — `t(_:_:)` and `t(_:arguments:)` format `%d` and `%@` across languages.
- `l10n.fallback-to-english` — missing or empty translations fall back to English, then to the key identifier.
- `l10n.localized-format` — number and date formatters return non-empty output in different languages.

The checks do no UI work and no network access. `LocalizationChecks.register()` must be called from the app test entry point alongside the other check suites.

## Limitations

- No plural or grammatical-gender engine; phrases are written whole per key. Languages with rich agreement (Hindi, German, French, Spanish, Portuguese) phrase descriptions so they do not depend on a runtime gender.
- No right-to-left language yet, so RTL layout has not been exercised beyond the `isRightToLeft` flag.
- No localized images or assets; only text is in the catalog.
- The wake phrase `Hey Mac` is intentionally not translated.
- The interface only changes language when `L10n.setLanguage(_:)` is called; it does not follow the system language live. On first launch, choose the initial language with `AppLanguage.matching(localeIdentifier: Locale.current.identifier)` if desired.
- Engine notices still arrive as protocol codes; mapping codes such as `missing_key`, `provider_error`, `timeout`, `unreachable`, `max_steps`, `cancelled` and `bad_config` to `error…` keys belongs to the UI layer that displays them.
