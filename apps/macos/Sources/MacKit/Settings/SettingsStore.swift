import Foundation
import Observation

/// UserDefaults keys shared by the settings UI, onboarding and the app shell.
public enum SettingsDefaultsKey {
    public static let provider = "mac.provider"
    public static let baseURL = "mac.baseURL"
    public static let model = "mac.model"
    public static let language = "mac.language"
    public static let speakAnswers = "mac.speakAnswers"
    public static let showNotchWhenIdle = "mac.showNotchWhenIdle"
    public static let didOnboard = "didOnboard"
}

/// A selectable reply language. `code` is the value sent to the engine.
public struct LanguageOption: Identifiable, Hashable, Sendable {
    public let code: String
    public let name: String

    public init(code: String, name: String) {
        self.code = code
        self.name = name
    }

    public var id: String { code }
}

/// Non-secret configuration plus the provider key, shared by Settings,
/// Onboarding and the engine bridge.
///
/// Non-secret values persist to `UserDefaults`; the API key persists only to
/// the injected `SecretStore` (the Keychain in the app). The key is never
/// logged, never written to defaults and only leaves the process inside a
/// `configure` message to the engine.
@MainActor
@Observable
public final class SettingsStore {
    public static let shared = SettingsStore()

    /// Provider identifiers understood by the engine.
    public enum Provider: String, CaseIterable, Identifiable, Sendable {
        case openai
        case anthropic
        case mock

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .openai: "OpenAI API (compatible)"
            case .anthropic: "Anthropic"
            case .mock: "Mock"
            }
        }

        /// Default endpoint for the provider. Mock talks to no network, so it
        /// has no base URL.
        public var defaultBaseURL: String {
            switch self {
            case .openai: "https://api.openai.com/v1"
            case .anthropic: "https://api.anthropic.com"
            case .mock: ""
            }
        }

        /// Hint shown in the empty model field. Not a restriction.
        public var modelPlaceholder: String {
            switch self {
            case .openai: "gpt-4.1-mini"
            case .anthropic: "Model id"
            case .mock: ""
            }
        }

        public var needsKey: Bool { self != .mock }

        /// Localized name for the settings UI. `title` stays the stable
        /// English identifier used by checks and logs.
        public var titleKey: L10nKey {
            switch self {
            case .openai: .settingsProviderOpenAI
            case .anthropic: .settingsProviderAnthropic
            case .mock: .settingsProviderMock
            }
        }
    }

    public static let languages: [LanguageOption] = [
        LanguageOption(code: "en", name: "English"),
        LanguageOption(code: "es", name: "Español"),
        LanguageOption(code: "fr", name: "Français"),
        LanguageOption(code: "de", name: "Deutsch"),
        LanguageOption(code: "it", name: "Italiano"),
        LanguageOption(code: "pt", name: "Português"),
        LanguageOption(code: "nl", name: "Nederlands"),
        LanguageOption(code: "ja", name: "日本語"),
        LanguageOption(code: "ko", name: "한국어"),
        LanguageOption(code: "zh", name: "中文"),
        LanguageOption(code: "hi", name: "हिन्दी"),
    ]

    public var provider: String
    public var baseURL: String
    public var model: String
    public var language: String
    public var speakAnswers: Bool
    /// The selected provider's key, loaded from the secret store and editable
    /// in the UI. Never persisted to defaults or logged.
    public var apiKey: String

    /// Whether the secret store holds a key for the selected provider. This
    /// tracks persisted state, not unsaved edits to `apiKey`.
    public private(set) var hasKey: Bool

    /// Called after `save()` persists a change so the shell can push a fresh
    /// `configure` message to the engine.
    public var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private let secrets: any SecretStore

    public init(defaults: UserDefaults = .standard, secrets: any SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets

        // Seed defaults, then load whatever is already persisted.
        self.provider = Provider.openai.rawValue
        self.baseURL = Provider.openai.defaultBaseURL
        self.model = ""
        self.language = "en"
        self.speakAnswers = false
        self.apiKey = ""
        self.hasKey = false

        load()
    }

    /// Default base URL for a provider id, falling back to OpenAI for unknown
    /// ids.
    public static func defaultBaseURL(for provider: String) -> String {
        Provider(rawValue: provider)?.defaultBaseURL ?? Provider.openai.defaultBaseURL
    }

    public static func providerTitle(for provider: String) -> String {
        Provider(rawValue: provider)?.title ?? Provider.openai.title
    }

    /// Reloads non-secret values from defaults and the key from the secret
    /// store.
    public func load() {
        let storedProvider = defaults.string(forKey: SettingsDefaultsKey.provider) ?? Provider.openai.rawValue
        let resolvedProvider = Provider(rawValue: storedProvider)?.rawValue ?? Provider.openai.rawValue
        provider = resolvedProvider
        baseURL = defaults.string(forKey: SettingsDefaultsKey.baseURL) ?? Self.defaultBaseURL(for: resolvedProvider)
        model = defaults.string(forKey: SettingsDefaultsKey.model) ?? ""
        language = defaults.string(forKey: SettingsDefaultsKey.language) ?? "en"
        if defaults.object(forKey: SettingsDefaultsKey.speakAnswers) == nil {
            speakAnswers = false
        } else {
            speakAnswers = defaults.bool(forKey: SettingsDefaultsKey.speakAnswers)
        }
        apiKey = storedKey(for: resolvedProvider)
        hasKey = !apiKey.isEmpty
    }

    /// Persists non-secret values to defaults and the selected provider's key
    /// to the secret store, then notifies `onChange`.
    public func save() {
        defaults.set(provider, forKey: SettingsDefaultsKey.provider)
        defaults.set(baseURL, forKey: SettingsDefaultsKey.baseURL)
        defaults.set(model, forKey: SettingsDefaultsKey.model)
        defaults.set(language, forKey: SettingsDefaultsKey.language)
        defaults.set(speakAnswers, forKey: SettingsDefaultsKey.speakAnswers)

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            apiKey = ""
            if secrets.delete(account: provider) {
                hasKey = false
            }
        } else {
            if trimmedKey != apiKey {
                apiKey = trimmedKey
            }
            let stored = secrets.set(account: provider, value: apiKey)
            hasKey = stored && !apiKey.isEmpty
        }

        onChange?()
    }

    /// Writes a key for the selected provider to the secret store and updates
    /// `apiKey`/`hasKey`. Passing an empty string removes that provider's key.
    /// Returns `false` only when the secret store refused the change.
    @discardableResult
    public func saveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard secrets.delete(account: provider) else { return false }
            apiKey = ""
            hasKey = false
            return true
        }
        guard secrets.set(account: provider, value: trimmed) else { return false }
        apiKey = trimmed
        hasKey = true
        return true
    }

    /// The stored key for `provider`, or `nil` when that provider has none.
    /// Reads only the secret store; never logs the value.
    public func apiKey(for provider: String) -> String? {
        let value = storedKey(for: provider)
        return value.isEmpty ? nil : value
    }

    private func storedKey(for provider: String) -> String {
        let raw = secrets.get(account: provider) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : trimmed
    }

    /// The protocol `configure` message for the engine. Safe to call after
    /// editing because it reads current values.
    public func configureMessage() -> [String: Any] {
        [
            "type": "configure",
            "provider": provider,
            "base_url": baseURL,
            "model": model,
            "api_key": apiKey,
            "language": language,
            "speak": speakAnswers,
        ]
    }

    /// Called when the provider picker changes. Replaces the base URL with the
    /// new provider's default only when the field is empty or still holds
    /// another provider's default, so custom endpoints survive a round trip.
    /// Mock keeps the current endpoint because it never uses it.
    public func providerDidChange(from oldValue: String, to newValue: String) {
        guard newValue != oldValue else { return }
        // Each provider has its own key; show the one saved for the new choice.
        apiKey = storedKey(for: newValue)
        hasKey = !apiKey.isEmpty
        guard newValue != Provider.mock.rawValue else { return }
        let knownDefaults = Provider.allCases.map(\.defaultBaseURL).filter { !$0.isEmpty }
        if baseURL.isEmpty || knownDefaults.contains(baseURL) {
            baseURL = Self.defaultBaseURL(for: newValue)
        }
    }
}
