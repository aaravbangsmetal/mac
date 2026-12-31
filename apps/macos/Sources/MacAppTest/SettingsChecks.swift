import Foundation
import MacKit

/// Deterministic checks for settings persistence, the configure message,
/// permission metadata and voice math. They use a temporary defaults suite and
/// an in-memory secret store, and never touch the real Keychain or TCC.
enum SettingsChecks {
    @MainActor
    static func register() {
        registerSettingsChecks()
        registerTabChecks()
        registerVoiceChecks()
        registerPermissionChecks()
        registerValidationChecks()
    }

    // MARK: Settings

    @MainActor
    private static func registerSettingsChecks() {
        check("settings.defaults") {
            let environment = try makeEnvironment()
            defer { environment.cleanup() }
            let store = environment.store

            try expectEqual(store.provider, "openai", "default provider")
            try expectEqual(store.baseURL, "https://api.openai.com/v1", "default base URL")
            try expectEqual(store.model, "", "default model")
            try expectEqual(store.language, "en", "default language")
            try expectEqual(store.speakAnswers, false, "default speak answers")
            try expectEqual(store.apiKey, "", "default key")
            try expect(!store.hasKey, "fresh store has no key")
            store.apiKey = "unsaved-draft"
            try expect(!store.hasKey, "typing a key does not mark it saved")
            store.apiKey = ""
            try expectEqual(SettingsDefaultsKey.provider, "mac.provider", "provider defaults key")
            try expectEqual(SettingsDefaultsKey.baseURL, "mac.baseURL", "base URL defaults key")
            try expectEqual(SettingsDefaultsKey.model, "mac.model", "model defaults key")
            try expectEqual(SettingsDefaultsKey.language, "mac.language", "language defaults key")
            try expectEqual(SettingsDefaultsKey.speakAnswers, "mac.speakAnswers", "speak defaults key")
            try expectEqual(SettingsDefaultsKey.showNotchWhenIdle, "mac.showNotchWhenIdle", "notch defaults key")
            try expectEqual(SettingsDefaultsKey.didOnboard, "didOnboard", "onboarding defaults key")
        }

        check("settings.configureMessage") {
            let environment = try makeEnvironment()
            defer { environment.cleanup() }
            let store = environment.store

            store.provider = "anthropic"
            store.baseURL = "https://api.anthropic.com"
            store.model = "test-model"
            store.language = "fr"
            store.speakAnswers = true
            store.apiKey = "test-placeholder-key"

            let message = store.configureMessage()
            try expectEqual(message["type"] as? String, "configure", "type")
            try expectEqual(message["provider"] as? String, "anthropic", "provider")
            try expectEqual(message["base_url"] as? String, "https://api.anthropic.com", "base_url")
            try expectEqual(message["model"] as? String, "test-model", "model")
            try expectEqual(message["api_key"] as? String, "test-placeholder-key", "api_key")
            try expectEqual(message["language"] as? String, "fr", "language")
            try expectEqual(message["speak"] as? Bool, true, "speak is a boolean")
            try expect(message["speak"] is Bool, "speak must not be a number")
            try expectEqual(Set(message.keys), [
                "type", "provider", "base_url", "model", "api_key", "language", "speak",
                "cli_command", "cli_protocol", "fallback_provider", "fallback_model",
                "fallback_base_url", "fallback_api_key",
            ], "configure fields")
            try expectEqual(message["cli_command"] as? String, "", "no CLI override by default")
            try expectEqual(message["fallback_provider"] as? String, "", "no fallback by default")

            store.provider = "mock"
            store.speakAnswers = false
            let mockMessage = store.configureMessage()
            try expectEqual(mockMessage["provider"] as? String, "mock", "mock provider")
            try expectEqual(mockMessage["speak"] as? Bool, false, "speak false")
        }

        check("settings.saveLoadRoundtrip") {
            let suiteName = "mac.settings.test.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw CheckFailure("could not create temporary UserDefaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let secrets = FakeSecretStore()
            let first = SettingsStore(defaults: defaults, secrets: secrets)
            var changeCount = 0
            first.onChange = { changeCount += 1 }

            first.provider = "openai"
            first.baseURL = "http://127.0.0.1:1234/v1"
            first.model = "local-model"
            first.language = "de"
            first.speakAnswers = true
            try expect(first.saveKey("fake-secret-value"), "saveKey succeeds")
            try expect(first.hasKey, "hasKey after saveKey")
            try expectEqual(secrets.get(account: "openai"), "fake-secret-value", "secret store holds saved key")
            try expectEqual(first.apiKey(for: "openai"), "fake-secret-value", "apiKey(for:) reads saved key")

            first.save()
            try expectEqual(changeCount, 1, "onChange called once per save")

            // The key must never land in defaults.
            let persistedStrings = defaults.dictionaryRepresentation().values.compactMap { $0 as? String }
            try expect(!persistedStrings.contains("fake-secret-value"), "key must not persist in UserDefaults")
            try expect(!persistedStrings.contains(where: { $0.contains("fake-secret-value") }), "key must not be embedded in defaults")
            try expectEqual(defaults.string(forKey: "mac.provider"), "openai", "provider persisted")
            try expectEqual(defaults.string(forKey: "mac.baseURL"), "http://127.0.0.1:1234/v1", "base URL persisted")
            try expectEqual(defaults.string(forKey: "mac.model"), "local-model", "model persisted")
            try expectEqual(defaults.string(forKey: "mac.language"), "de", "language persisted")
            try expectEqual(defaults.bool(forKey: "mac.speakAnswers"), true, "speak persisted")

            let second = SettingsStore(defaults: defaults, secrets: secrets)
            try expectEqual(second.provider, "openai", "loaded provider")
            try expectEqual(second.baseURL, "http://127.0.0.1:1234/v1", "loaded base URL")
            try expectEqual(second.model, "local-model", "loaded model")
            try expectEqual(second.language, "de", "loaded language")
            try expectEqual(second.speakAnswers, true, "loaded speak answers")
            try expectEqual(second.apiKey, "fake-secret-value", "key loaded from secret store")
            try expect(second.hasKey, "hasKey after load")

            let message = second.configureMessage()
            try expectEqual(message["base_url"] as? String, "http://127.0.0.1:1234/v1", "roundtrip base_url")
            try expectEqual(message["api_key"] as? String, "fake-secret-value", "roundtrip api_key")
            try expectEqual(message["speak"] as? Bool, true, "roundtrip speak")

            // Saving with the loaded key keeps it in the secret store.
            second.save()
            try expectEqual(secrets.get(account: "openai"), "fake-secret-value", "save keeps loaded key")

            // Clearing the key removes it from memory and the secret store.
            try expect(second.saveKey("   "), "clearing key succeeds")
            try expect(!second.hasKey, "hasKey false after clearing")
            try expectEqual(second.apiKey, "", "apiKey cleared in memory")
            try expectEqual(secrets.get(account: "openai"), nil, "secret store cleared")
            try expectEqual(second.apiKey(for: "openai"), nil, "apiKey(for:) nil after clearing")
            second.save()
            let third = SettingsStore(defaults: defaults, secrets: secrets)
            try expectEqual(third.apiKey, "", "cleared key stays cleared")
            try expect(!third.hasKey, "cleared store has no key")
        }

        check("settings.perProviderKeys") {
            let environment = try makeEnvironment()
            defer { environment.cleanup() }
            let store = environment.store
            let secrets = environment.secrets

            try expect(store.saveKey("openai-placeholder"), "save openai key")
            store.save()

            store.provider = "anthropic"
            store.providerDidChange(from: "openai", to: "anthropic")
            try expectEqual(store.apiKey, "", "anthropic starts without a key")
            try expect(!store.hasKey, "no anthropic key yet")
            try expect(store.saveKey("anthropic-placeholder"), "save anthropic key")
            store.save()

            try expectEqual(secrets.get(account: "openai"), "openai-placeholder", "openai key retained")
            try expectEqual(secrets.get(account: "anthropic"), "anthropic-placeholder", "anthropic key stored")
            try expectEqual(store.apiKey(for: "openai"), "openai-placeholder", "openai key lookup")
            try expectEqual(store.apiKey(for: "anthropic"), "anthropic-placeholder", "anthropic key lookup")
            try expectEqual(store.apiKey(for: "mock"), nil, "mock has no key")

            store.provider = "openai"
            store.providerDidChange(from: "anthropic", to: "openai")
            try expectEqual(store.apiKey, "openai-placeholder", "switching back restores openai key")

            // Clearing one provider's key leaves the other untouched.
            try expect(store.saveKey(""), "clear openai key")
            try expectEqual(store.apiKey(for: "openai"), nil, "openai key removed")
            try expectEqual(store.apiKey(for: "anthropic"), "anthropic-placeholder", "anthropic key untouched")
        }

        check("settings.providerBaseURLs") {
            try expectEqual(SettingsStore.defaultBaseURL(for: "openai"), "https://api.openai.com/v1", "openai base URL")
            try expectEqual(SettingsStore.defaultBaseURL(for: "anthropic"), "https://api.anthropic.com", "anthropic base URL")
            try expectEqual(SettingsStore.defaultBaseURL(for: "mock"), "", "mock has no endpoint")
            try expectEqual(SettingsStore.defaultBaseURL(for: "unknown"), SettingsStore.Provider.openai.defaultBaseURL, "unknown falls back to openai")
            try expectEqual(SettingsStore.Provider.openai.modelPlaceholder, "gpt-4.1-mini", "openai model placeholder")
            try expect(SettingsStore.Provider.openai.needsKey, "openai needs a key")
            try expect(SettingsStore.Provider.anthropic.needsKey, "anthropic needs a key")
            try expect(!SettingsStore.Provider.mock.needsKey, "mock needs no key")
            try expectEqual(SettingsStore.providerTitle(for: "openai"), "OpenAI API (compatible)", "openai title")
            try expectEqual(SettingsStore.providerTitle(for: "anthropic"), "Anthropic", "anthropic title")
            try expectEqual(SettingsStore.providerTitle(for: "mock"), "Mock", "mock title")
        }

        check("settings.providerBaseURLShift") {
            let environment = try makeEnvironment()
            defer { environment.cleanup() }
            let store = environment.store

            store.provider = "anthropic"
            store.providerDidChange(from: "openai", to: "anthropic")
            try expectEqual(store.baseURL, "https://api.anthropic.com", "default endpoint follows provider")

            // A custom endpoint belongs to that provider's profile only.
            store.baseURL = "http://127.0.0.1:8080/v1"
            store.provider = "openai"
            store.providerDidChange(from: "anthropic", to: "openai")
            try expectEqual(store.baseURL, "https://api.openai.com/v1", "another provider does not inherit the endpoint")

            store.provider = "anthropic"
            store.providerDidChange(from: "openai", to: "anthropic")
            try expectEqual(store.baseURL, "http://127.0.0.1:8080/v1", "custom endpoint restored on its own profile")

            store.provider = "mock"
            store.providerDidChange(from: "anthropic", to: "mock")
            try expectEqual(store.baseURL, "", "mock has no endpoint")
        }
    }

    // MARK: Tabs

    @MainActor
    private static func registerTabChecks() {
        check("settings.tabs") {
            try expectEqual(
                SettingsTab.allCases.map(\.title),
                ["General", "Brains", "Voice", "Memory", "Skills", "Connections", "Permissions", "About"],
                "settings tab titles"
            )
            try expectEqual(
                SettingsTab.allCases.map(\.systemImage),
                ["gearshape", "brain", "waveform", "clock.arrow.circlepath", "wand.and.stars", "link", "lock.shield", "info.circle"],
                "settings tab symbols"
            )
            try expectEqual(Set(SettingsTab.allCases.map(\.id)).count, 8, "settings tab ids are unique")
            for language in AppLanguage.allCases {
                for tab in SettingsTab.allCases {
                    let title = L10n.translation(for: tab.titleKey, language: language)
                    try expect(!title.isEmpty, "\(language.rawValue).\(tab.rawValue) title is empty")
                    try expect(title != tab.titleKey.rawValue, "\(language.rawValue).\(tab.rawValue) title falls back to key")
                }
            }
        }
    }

    // MARK: Voice

    @MainActor
    private static func registerVoiceChecks() {
        check("voice.math") {
            try expectEqual(VoiceMath.rms([]), 0, "empty samples are silent")
            try expect(abs(VoiceMath.rms([1, -1]) - 1) < 0.0001, "full-scale RMS")
            try expect(abs(VoiceMath.rms([0.5, -0.5, 0.5, -0.5]) - 0.5) < 0.0001, "half-scale RMS")
            try expect(abs(VoiceMath.rms([0, 0, 0, 0])) < 0.0001, "zero samples give zero RMS")

            try expectEqual(VoiceMath.level(fromRMS: 0), 0, "zero RMS maps to 0")
            try expectEqual(VoiceMath.level(fromRMS: -0.2), 0, "negative RMS maps to 0")
            try expectEqual(VoiceMath.level(fromRMS: .nan), 0, "NaN RMS maps to 0")
            try expectEqual(VoiceMath.level(fromRMS: 1), 1, "full scale maps to 1")
            try expectEqual(VoiceMath.level(fromRMS: 10), 1, "over scale clamps to 1")

            let quiet = VoiceMath.level(fromRMS: 0.01)
            let loud = VoiceMath.level(fromRMS: 0.1)
            try expect(quiet > 0 && quiet < 1, "quiet speech stays inside the meter")
            try expect(loud > quiet, "level rises with amplitude")
            try expect(loud <= 1, "level clamps at 1")
        }

        check("voice.recognizerLocale") {
            try expect(VoiceController.isLanguageSupported("en"), "English speech recognition")
            try expect(VoiceController.isLanguageSupported("en-US"), "English (US) speech recognition")
            try expect(!VoiceController.isLanguageSupported(""), "empty language is unsupported")
            try expectEqual(VoiceController.recognizerLocale(for: "en").identifier, "en-US", "en resolves to en-US")
            try expectEqual(VoiceController.recognizerLocale(for: "en-GB").identifier, "en-GB", "exact region is preserved")
            try expect(
                VoiceController.recognizerLocale(for: "zz").identifier.lowercased().hasPrefix("en"),
                "unsupported language falls back to English"
            )
        }
    }

    // MARK: Permissions

    @MainActor
    private static func registerPermissionChecks() {
        check("permissions.statesAndPanes") {
            try expectEqual(PermissionsCenter.PermissionState.granted.title, "Granted", "granted title")
            try expectEqual(PermissionsCenter.PermissionState.denied.title, "Denied", "denied title")
            try expectEqual(PermissionsCenter.PermissionState.notDetermined.title, "Not granted", "not determined title")
            try expectEqual(PermissionsCenter.PermissionState.unavailable.title, "Unavailable", "unavailable title")
            try expect(PermissionsCenter.PermissionState.granted.isGranted, "granted reports granted")
            try expect(!PermissionsCenter.PermissionState.denied.isGranted, "denied is not granted")

            try expectEqual(
                PermissionsCenter.PermissionKind.allCases.map(\.title),
                ["Accessibility", "Screen Recording", "Microphone", "Speech Recognition"],
                "permission titles"
            )
            try expectEqual(PermissionsCenter.PermissionKind.accessibility.systemImage, "accessibility", "accessibility symbol")
            try expectEqual(PermissionsCenter.PermissionKind.screenRecording.systemImage, "record.circle", "screen recording symbol")
            try expectEqual(PermissionsCenter.PermissionKind.microphone.systemImage, "mic", "microphone symbol")
            try expectEqual(PermissionsCenter.PermissionKind.speechRecognition.systemImage, "waveform", "speech symbol")

            let expectedFragments: [PermissionsCenter.PermissionKind: String] = [
                .accessibility: "Privacy_Accessibility",
                .screenRecording: "Privacy_ScreenCapture",
                .microphone: "Privacy_Microphone",
                .speechRecognition: "Privacy_SpeechRecognition",
            ]
            for kind in PermissionsCenter.PermissionKind.allCases {
                try expectEqual(kind.settingsURL?.scheme, "x-apple.systempreferences", "\(kind.rawValue) uses the settings URL scheme")
                try expect(
                    kind.settingsURLString.contains(expectedFragments[kind] ?? ""),
                    "\(kind.rawValue) deep-links to its exact pane"
                )
                try expect(!kind.summary.isEmpty, "\(kind.rawValue) has an explanation")
                try expect(!kind.systemImage.isEmpty, "\(kind.rawValue) has a symbol")
            }
        }
    }

    // MARK: Pure validation helpers

    @MainActor
    private static func registerValidationChecks() {
        check("settings.retention-options") {
            try expectEqual(
                ScreenMemoryRetentionInterval.allCases.map(\.minutes),
                [15, 60, 480, 0],
                "retention options are minutes"
            )
            try expectEqual(ScreenMemoryRetentionInterval.matching(minutes: 15), .fifteenMinutes, "15 minutes")
            try expectEqual(ScreenMemoryRetentionInterval.matching(minutes: 60), .oneHour, "1 hour")
            try expectEqual(ScreenMemoryRetentionInterval.matching(minutes: 480), .eightHours, "8 hours")
            try expectEqual(ScreenMemoryRetentionInterval.matching(minutes: 0), .untilCleared, "until cleared")
            try expectEqual(ScreenMemoryRetentionInterval.matching(minutes: 999), .oneHour, "unknown falls back to one hour")
            for option in ScreenMemoryRetentionInterval.allCases {
                try expectEqual(option.id, option.minutes, "id equals minutes")
                let key = option.titleKey
                for language in AppLanguage.allCases {
                    let value = L10n.translation(for: key, language: language)
                    try expect(!value.isEmpty, "\(language.rawValue).\(key.rawValue) is empty")
                }
            }
        }

        check("settings.browser-bridge-validation") {
            let validID = "abcdefghijklmnopabcdefghijklmnop"
            try expectEqual(BrowserBridgeSetup.validation(for: ""), .empty, "empty id")
            try expectEqual(BrowserBridgeSetup.validation(for: "   \n"), .empty, "whitespace id")
            try expectEqual(BrowserBridgeSetup.validation(for: validID), .valid, "valid id")
            try expectEqual(BrowserBridgeSetup.validation(for: "  \(validID)  "), .valid, "valid id with whitespace")
            try expectEqual(BrowserBridgeSetup.validation(for: String(repeating: "a", count: 31)), .invalid, "short id")
            try expectEqual(BrowserBridgeSetup.validation(for: String(repeating: "A", count: 32)), .invalid, "uppercase id")
            try expectEqual(BrowserBridgeSetup.validation(for: String(repeating: "a", count: 31) + "q"), .invalid, "out of range letter")
            try expectEqual(BrowserBridgeSetup.validExtensionID(from: "  \(validID)\n"), validID, "normalized valid id")
            try expect(BrowserBridgeSetup.validExtensionID(from: "bad") == nil, "invalid id is nil")
            try expectEqual(BrowserBridgeSetup.normalizedExtensionID("  abc  "), "abc", "trim helper")
        }

        check("settings.speech-manifest-url") {
            try expectEqual(SpeechManifestURLValidator.validate("https://example.com/packs.json")?.absoluteString, "https://example.com/packs.json", "https url")
            try expectEqual(SpeechManifestURLValidator.validate("  https://example.com/packs.json  ")?.absoluteString, "https://example.com/packs.json", "trimmed https url")
            try expect(SpeechManifestURLValidator.validate("https://example.com:8443/a/b?x=1") != nil, "port, path and query")
            try expect(SpeechManifestURLValidator.validate("http://example.com/packs.json") == nil, "http rejected")
            try expect(SpeechManifestURLValidator.validate("file:///tmp/packs.json") == nil, "file url rejected")
            try expect(SpeechManifestURLValidator.validate("https://") == nil, "missing host rejected")
            try expect(SpeechManifestURLValidator.validate("https:///packs.json") == nil, "empty host rejected")
            try expect(SpeechManifestURLValidator.validate("not a url") == nil, "garbage rejected")
            try expect(SpeechManifestURLValidator.validate("") == nil, "empty rejected")
        }
    }

    // MARK: Helpers

    @MainActor
    private struct TestEnvironment {
        let suiteName: String
        let defaults: UserDefaults
        let secrets: FakeSecretStore
        let store: SettingsStore

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    @MainActor
    private static func makeEnvironment() throws -> TestEnvironment {
        let suiteName = "mac.settings.test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("could not create temporary UserDefaults suite")
        }
        let secrets = FakeSecretStore()
        let store = SettingsStore(defaults: defaults, secrets: secrets)
        return TestEnvironment(suiteName: suiteName, defaults: defaults, secrets: secrets, store: store)
    }
}
