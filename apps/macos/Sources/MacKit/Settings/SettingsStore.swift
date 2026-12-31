import Foundation
import Observation
import Dispatch
import Darwin

/// UserDefaults keys shared by the settings UI, onboarding and the app shell.
public enum SettingsDefaultsKey {
    public static let provider = "mac.provider"
    public static let baseURL = "mac.baseURL"
    public static let model = "mac.model"
    public static let language = "mac.language"
    public static let speakAnswers = "mac.speakAnswers"
    public static let showNotchWhenIdle = "mac.showNotchWhenIdle"
    /// Persisted `BrowserHandler.identifier`; empty means the system default.
    public static let preferredBrowser = "mac.preferredBrowser"
    public static let didOnboard = "didOnboard"
    /// JSON-encoded `[providerId: ProviderProfile]`: endpoint, model, recent
    /// models, CLI command/protocol overrides and fallback per profile.
    public static let providerProfiles = "mac.providerProfiles"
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

/// A route's Mac desktop-tool capability. Mirrors the engine's readiness
/// table so the UI never claims more than the adapter can do.
public enum ProviderDesktopTools: String, Equatable, Sendable {
    case full
    case textOnly = "text_only"
    case none
}

public struct ProviderCapabilities: Equatable, Sendable {
    public let images: Bool
    public let tools: Bool
    public let desktopTools: ProviderDesktopTools

    public init(images: Bool, tools: Bool, desktopTools: ProviderDesktopTools) {
        self.images = images
        self.tools = tools
        self.desktopTools = desktopTools
    }
}

public enum ProviderVerification: String, Equatable, Sendable {
    case testedAdapter = "tested_adapter"
    case localMock = "local_mock"
    case genericUnverified = "generic_unverified"
}

/// Non-secret configuration for one provider route. Stored per provider id so
/// changing provider cannot reuse another profile's endpoint, model list,
/// command override or fallback.
public struct ProviderProfile: Codable, Equatable, Sendable {
    public var baseURL: String = ""
    public var model: String = ""
    public var models: [String] = []
    public var command: String = ""
    public var protocolName: String = ""
    public var fallbackProvider: String = ""
    public var fallbackModel: String = ""

    public init(
        baseURL: String = "",
        model: String = "",
        models: [String] = [],
        command: String = "",
        protocolName: String = "",
        fallbackProvider: String = "",
        fallbackModel: String = ""
    ) {
        self.baseURL = baseURL
        self.model = model
        self.models = models
        self.command = command
        self.protocolName = protocolName
        self.fallbackProvider = fallbackProvider
        self.fallbackModel = fallbackModel
    }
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

    /// Provider identifiers understood by the engine and the readiness table.
    public enum Provider: String, CaseIterable, Identifiable, Sendable {
        case openai
        case anthropic
        case gemini
        case grok
        case mock
        case codex
        case claude
        case opencode
        case cursor
        case kiro
        case antigravity
        case pi
        case freebuff

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .openai: "OpenAI API (compatible)"
            case .anthropic: "Anthropic"
            case .gemini: "Gemini"
            case .grok: "Grok"
            case .mock: "Mock"
            case .codex: "Codex CLI"
            case .claude: "Claude CLI"
            case .opencode: "OpenCode CLI"
            case .cursor: "Cursor CLI"
            case .kiro: "Kiro CLI"
            case .antigravity: "Antigravity CLI"
            case .pi: "Pi CLI"
            case .freebuff: "Freebuff CLI"
            }
        }

        /// Default endpoint for API providers; empty for CLI and mock routes.
        public var defaultBaseURL: String {
            switch self {
            case .openai: "https://api.openai.com/v1"
            case .anthropic: "https://api.anthropic.com"
            case .gemini: "https://generativelanguage.googleapis.com/v1beta"
            case .grok: "https://api.x.ai/v1"
            case .mock, .codex, .claude, .opencode, .cursor, .kiro, .antigravity, .pi, .freebuff: ""
            }
        }

        /// Hint shown in the empty model field. Not a restriction.
        public var modelPlaceholder: String {
            switch self {
            case .openai: "gpt-4.1-mini"
            case .anthropic: "claude-sonnet-4"
            case .gemini: "gemini-2.5-flash"
            case .grok: "grok-4"
            case .mock: ""
            case .codex, .claude, .opencode, .cursor, .kiro, .antigravity, .pi, .freebuff: "CLI default"
            }
        }

        public var needsKey: Bool {
            switch self {
            case .openai, .anthropic, .gemini, .grok: true
            default: false
            }
        }

        public var isCLI: Bool {
            switch self {
            case .codex, .claude, .opencode, .cursor, .kiro, .antigravity, .pi, .freebuff: true
            default: false
            }
        }

        /// CLI executable looked up on PATH when no command override is set.
        public var cliCommand: String {
            switch self {
            case .codex: "codex"
            case .claude: "claude"
            case .opencode: "opencode"
            case .cursor: "cursor-agent"
            case .kiro: "kiro-cli"
            case .antigravity: "antigravity"
            case .pi: "pi"
            case .freebuff: "freebuff"
            default: ""
            }
        }

        /// Protocol spoken by the route's adapter.
        public var cliProtocol: String {
            switch self {
            case .codex: "app-server"
            case .claude, .cursor, .pi, .freebuff: "stream-json"
            case .opencode, .kiro, .antigravity: "acp"
            default: ""
            }
        }

        /// Routes whose CLI protocol is verified by fixtures with full tool
        /// delegation; generic profiles stay text-only until confirmed.
        public var verification: ProviderVerification {
            switch self {
            case .mock: .localMock
            case .cursor, .kiro, .antigravity, .pi, .freebuff: .genericUnverified
            default: .testedAdapter
            }
        }

        public var capabilities: ProviderCapabilities {
            switch self {
            case .openai, .anthropic, .gemini, .grok:
                ProviderCapabilities(images: true, tools: true, desktopTools: .full)
            case .mock:
                ProviderCapabilities(images: false, tools: true, desktopTools: .full)
            case .codex, .claude, .opencode:
                ProviderCapabilities(images: false, tools: true, desktopTools: .full)
            case .cursor, .kiro, .antigravity, .pi, .freebuff:
                ProviderCapabilities(images: false, tools: false, desktopTools: .textOnly)
            }
        }

        /// Localized name for the settings UI. `title` stays the stable
        /// English identifier used by checks and logs.
        public var titleKey: L10nKey {
            switch self {
            case .openai: .settingsProviderOpenAI
            case .anthropic: .settingsProviderAnthropic
            case .gemini: .settingsProviderGemini
            case .grok: .settingsProviderGrok
            case .mock: .settingsProviderMock
            case .codex: .settingsProviderCodex
            case .claude: .settingsProviderClaude
            case .opencode: .settingsProviderOpencode
            case .cursor: .settingsProviderCursor
            case .kiro: .settingsProviderKiro
            case .antigravity: .settingsProviderAntigravity
            case .pi: .settingsProviderPi
            case .freebuff: .settingsProviderFreebuff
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
    /// Chosen web-link handler from the discovered browser list, or empty to
    /// use the system default. Never sent to the engine.
    public var preferredBrowser: String
    /// The selected provider's key, loaded from the secret store and editable
    /// in the UI. Never persisted to defaults or logged.
    public var apiKey: String
    /// Optional CLI command override for the selected CLI route.
    public var cliCommand: String
    /// Optional CLI protocol override (`""` keeps the route default).
    public var cliProtocol: String
    /// Optional user-configured fallback provider/model for the selected route.
    public var fallbackProvider: String
    public var fallbackModel: String
    /// Recent manual models remembered for the selected provider.
    public var recentModels: [String]
    /// In-memory model lists discovered by an on-demand probe, per provider.
    public var discoveredModels: [String: [String]]

    /// Whether the secret store holds a key for the selected provider. This
    /// tracks persisted state, not unsaved edits to `apiKey`.
    public private(set) var hasKey: Bool

    /// Called after `save()` persists a change so the shell can push a fresh
    /// `configure` message to the engine.
    public var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private let secrets: any SecretStore
    private var profiles: [String: ProviderProfile]

    public init(defaults: UserDefaults = .standard, secrets: any SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets
        self.provider = Provider.openai.rawValue
        self.baseURL = Provider.openai.defaultBaseURL
        self.model = ""
        self.language = "en"
        self.speakAnswers = false
        self.preferredBrowser = ""
        self.apiKey = ""
        self.cliCommand = ""
        self.cliProtocol = ""
        self.fallbackProvider = ""
        self.fallbackModel = ""
        self.recentModels = []
        self.discoveredModels = [:]
        self.hasKey = false
        self.profiles = [:]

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

    public var selectedProvider: Provider {
        Provider(rawValue: provider) ?? .openai
    }

    /// The stored profile for `provider`, or its defaults when none was saved.
    public func profile(for providerID: String) -> ProviderProfile {
        if let stored = profiles[providerID] { return stored }
        return ProviderProfile(baseURL: Self.defaultBaseURL(for: providerID))
    }

    /// Reloads non-secret values from defaults and the key from the secret
    /// store.
    public func load() {
        let storedProvider = defaults.string(forKey: SettingsDefaultsKey.provider) ?? Provider.openai.rawValue
        let resolvedProvider = Provider(rawValue: storedProvider)?.rawValue ?? Provider.openai.rawValue
        provider = resolvedProvider

        var loaded: [String: ProviderProfile] = [:]
        if let data = defaults.data(forKey: SettingsDefaultsKey.providerProfiles),
           let decoded = try? JSONDecoder().decode([String: ProviderProfile].self, from: data) {
            loaded = decoded
        }

        if loaded[resolvedProvider] == nil {
            // Migrate the legacy single-profile keys into this provider only.
            var migrated = ProviderProfile(baseURL: Self.defaultBaseURL(for: resolvedProvider))
            if let legacyBase = defaults.string(forKey: SettingsDefaultsKey.baseURL) {
                migrated.baseURL = legacyBase
            }
            migrated.model = defaults.string(forKey: SettingsDefaultsKey.model) ?? ""
            loaded[resolvedProvider] = migrated
        }
        profiles = loaded
        applyProfile(profile(for: resolvedProvider))

        language = defaults.string(forKey: SettingsDefaultsKey.language) ?? "en"
        if defaults.object(forKey: SettingsDefaultsKey.speakAnswers) == nil {
            speakAnswers = false
        } else {
            speakAnswers = defaults.bool(forKey: SettingsDefaultsKey.speakAnswers)
        }
        preferredBrowser = (defaults.string(forKey: SettingsDefaultsKey.preferredBrowser) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        apiKey = storedKey(for: resolvedProvider)
        hasKey = !apiKey.isEmpty
    }

    private func applyProfile(_ profile: ProviderProfile) {
        baseURL = profile.baseURL
        model = profile.model
        cliCommand = profile.command
        cliProtocol = profile.protocolName
        fallbackProvider = profile.fallbackProvider
        fallbackModel = profile.fallbackModel
        recentModels = profile.models
    }

    private func captureVisibleIntoProfile() {
        var profile = profile(for: provider)
        profile.baseURL = baseURL
        profile.model = model
        profile.command = cliCommand
        profile.protocolName = cliProtocol
        profile.fallbackProvider = fallbackProvider
        profile.fallbackModel = fallbackModel
        profiles[provider] = profile
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: SettingsDefaultsKey.providerProfiles)
        }
    }

    /// Adds `model` to the selected provider's remembered model list.
    public func rememberModel(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, selectedProvider != .mock else {
            recentModels = profile(for: provider).models
            return
        }
        var profile = profile(for: provider)
        profile.models.removeAll { $0 == trimmed }
        profile.models.insert(trimmed, at: 0)
        if profile.models.count > 20 {
            profile.models = Array(profile.models.prefix(20))
        }
        profiles[provider] = profile
        recentModels = profile.models
    }

    /// Records models discovered by an on-demand probe. Kept in memory only;
    /// the manual model field always remains available.
    public func setDiscoveredModels(_ models: [String], for providerID: String) {
        discoveredModels[providerID] = Array(models.prefix(100))
    }

    /// Suggestions for the model field: remembered models first, then
    /// discovered ones for the same provider only.
    public func modelSuggestions(for providerID: String) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for list in [profile(for: providerID).models, discoveredModels[providerID] ?? []] {
            for item in list where seen.insert(item).inserted {
                out.append(item)
            }
        }
        return Array(out.prefix(40))
    }

    /// Persists non-secret values to defaults and the selected provider's key
    /// to the secret store, then notifies `onChange`.
    public func save() {
        if selectedProvider != .mock {
            rememberModel(model)
        }
        captureVisibleIntoProfile()
        persistProfiles()

        defaults.set(provider, forKey: SettingsDefaultsKey.provider)
        defaults.set(baseURL, forKey: SettingsDefaultsKey.baseURL)
        defaults.set(model, forKey: SettingsDefaultsKey.model)
        defaults.set(language, forKey: SettingsDefaultsKey.language)
        defaults.set(speakAnswers, forKey: SettingsDefaultsKey.speakAnswers)
        preferredBrowser = BrowserCatalog.normalize(preferredBrowser)
        defaults.set(preferredBrowser, forKey: SettingsDefaultsKey.preferredBrowser)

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
        var message: [String: Any] = [
            "type": "configure",
            "provider": provider,
            "base_url": baseURL,
            "model": model,
            "api_key": apiKey,
            "language": language,
            "speak": speakAnswers,
        ]
        let trimmedCommand = cliCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFallback = fallbackProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackProfile = profile(for: trimmedFallback)
        let fallbackBase = trimmedFallback.isEmpty
            ? ""
            : (fallbackProfile.baseURL.isEmpty
                ? Self.defaultBaseURL(for: trimmedFallback)
                : fallbackProfile.baseURL)
        // Always include the optional route fields: an omitted field keeps
        // the engine's previous value, while an empty string clears it. This
        // is what lets removing a CLI override or fallback take effect.
        message["cli_command"] = trimmedCommand
        message["cli_protocol"] = cliProtocol
        message["fallback_provider"] = trimmedFallback
        message["fallback_model"] = trimmedFallback.isEmpty ? "" : fallbackModel
        message["fallback_base_url"] = fallbackBase
        message["fallback_api_key"] = trimmedFallback.isEmpty ? "" : (apiKey(for: trimmedFallback) ?? "")
        return message
    }

    /// Called when the provider picker changes. Stashes the visible edits in
    /// the old provider's profile and loads the new provider's own endpoint,
    /// model, remembered models, command overrides, fallback and key. Nothing
    /// from the old profile is reused by the new one.
    public func providerDidChange(from oldValue: String, to newValue: String) {
        guard newValue != oldValue else { return }
        if Provider(rawValue: oldValue) != nil {
            var old = profile(for: oldValue)
            old.baseURL = baseURL
            old.model = model
            old.command = cliCommand
            old.protocolName = cliProtocol
            old.fallbackProvider = fallbackProvider
            old.fallbackModel = fallbackModel
            profiles[oldValue] = old
        }
        applyProfile(profile(for: newValue))
        apiKey = storedKey(for: newValue)
        hasKey = !apiKey.isEmpty
        // Switching provider is a complete user choice: remember it at once
        // so closing Settings without pressing Save cannot revert the route.
        persistProfiles()
        defaults.set(provider, forKey: SettingsDefaultsKey.provider)
        defaults.set(baseURL, forKey: SettingsDefaultsKey.baseURL)
        defaults.set(model, forKey: SettingsDefaultsKey.model)
    }
}

// MARK: - URL validation (mirrors engine http.validateBaseUrl)

public enum ProviderURLValidator {
    public static func validate(_ baseURL: String) -> Bool {
        if baseURL.isEmpty { return true }
        for scalar in baseURL.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7f { return false }
        }
        guard let components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" { return isLoopback(host) }
        return false
    }

    static func isLoopback(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]"
    }
}

// MARK: - CLI readiness probing

public enum CLISignInStatus: Equatable, Sendable {
    case unknown
    case signedIn(label: String?)
    case signedOut
}

public struct CLIProbeResult: Equatable, Sendable {
    public let installed: Bool
    public let path: String?
    public let version: String?
    public let signIn: CLISignInStatus

    public init(installed: Bool, path: String?, version: String?, signIn: CLISignInStatus) {
        self.installed = installed
        self.path = path
        self.version = version
        self.signIn = signIn
    }
}

/// Pure parsing and bounded process execution for CLI route readiness.
/// Results depend only on the executable and its short `--version` output;
/// nothing is persisted and no output is ever logged.
public enum CLIProbe {
    static let maxOutputBytes = 8192

    public static func resolveExecutable(
        command: String,
        pathEnv: String,
        isExecutable: (String) -> Bool
    ) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("/") {
            return isExecutable(trimmed) ? trimmed : nil
        }
        for directory in pathEnv.split(separator: ":", omittingEmptySubsequences: false) {
            guard !directory.isEmpty else { continue }
            let base = directory.hasSuffix("/") ? String(directory.dropLast()) : String(directory)
            let candidate = base + "/" + trimmed
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    public static func parseVersion(_ output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let cleanedScalars = rawLine.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }
            let cleaned = String(String.UnicodeScalarView(cleanedScalars))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { continue }
            return String(cleaned.prefix(80))
        }
        return nil
    }

    public static func signInArguments(for routeID: String) -> [String]? {
        if routeID == SettingsStore.Provider.codex.rawValue { return ["login", "status"] }
        return nil
    }

    public static func parseSignIn(routeID: String, exitCode: Int32, output: String) -> CLISignInStatus {
        guard routeID == SettingsStore.Provider.codex.rawValue else { return .unknown }
        let lower = output.lowercased()
        if exitCode == 0 {
            return .signedIn(label: parseVersion(output))
        }
        if lower.contains("not logged in") || lower.contains("not signed in")
            || lower.contains("login required") || lower.contains("not authenticated") {
            return .signedOut
        }
        return .unknown
    }

    private final class OutputBox: @unchecked Sendable {
        var data = Data()
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> (exitCode: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        process.environment = ProcessInfo.processInfo.environment
        do {
            try process.run()
        } catch {
            return nil
        }
        let box = OutputBox()
        let reader = pipe.fileHandleForReading
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.data = reader.readDataToEndOfFile()
            semaphore.signal()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(0.3)
            while process.isRunning && Date() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        _ = semaphore.wait(timeout: .now() + 1.0)
        let exitCode: Int32 = process.isRunning ? -1 : process.terminationStatus
        let bounded = box.data.prefix(maxOutputBytes)
        let output = String(decoding: bounded, as: UTF8.self)
        return (exitCode, output)
    }

    /// Probes one CLI route on a utility task so the main actor is never
    /// blocked. Runs `<command> --version` and, where a status subcommand is
    /// known, a short sign-in check.
    public static func probe(routeID: String, command: String) async -> CLIProbeResult {
        await Task.detached(priority: .utility) { () -> CLIProbeResult in
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? (SettingsStore.Provider(rawValue: routeID)?.cliCommand ?? "") : trimmed
            guard !name.isEmpty else {
                return CLIProbeResult(installed: false, path: nil, version: nil, signIn: .unknown)
            }
            let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
            let executable = resolveExecutable(command: name, pathEnv: pathEnv) { path in
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                return exists && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
            }
            guard let executable else {
                return CLIProbeResult(installed: false, path: nil, version: nil, signIn: .unknown)
            }
            var version: String?
            if let result = runProcess(executable: executable, arguments: ["--version"], timeout: 1.5) {
                version = parseVersion(result.output)
            }
            var signIn: CLISignInStatus = .unknown
            if let args = signInArguments(for: routeID),
               let result = runProcess(executable: executable, arguments: args, timeout: 1.5) {
                signIn = parseSignIn(routeID: routeID, exitCode: result.exitCode, output: result.output)
            }
            return CLIProbeResult(installed: true, path: executable, version: version, signIn: signIn)
        }.value
    }
}

/// Bounded in-memory cache for CLI probes. Cleared when the app exits; never
/// written to disk.
@MainActor
public final class CLIProbeCache {
    public static let shared = CLIProbeCache()
    private var entries: [String: CLIProbeResult] = [:]

    public init() {}

    private func key(routeID: String, command: String) -> String {
        routeID + "\u{0}" + command.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func cached(routeID: String, command: String) -> CLIProbeResult? {
        entries[key(routeID: routeID, command: command)]
    }

    @discardableResult
    public func probe(routeID: String, command: String, refresh: Bool = false) async -> CLIProbeResult {
        let cacheKey = key(routeID: routeID, command: command)
        if !refresh, let existing = entries[cacheKey] {
            return existing
        }
        let result = await CLIProbe.probe(routeID: routeID, command: command)
        entries[cacheKey] = result
        return result
    }
}

// MARK: - On-demand API connection probe

public enum ProviderProbeOutcome: Equatable, Sendable {
    case ok(modelCount: Int)
    case mockReady
    case missingKey
    case missingModel
    case invalidURL
    case unauthorized
    case rateLimited
    case badRequest
    case serverError
    case unreachable
    case timeout
}

public struct ProviderProbeResult: Equatable, Sendable {
    public let outcome: ProviderProbeOutcome
    public let models: [String]

    public init(outcome: ProviderProbeOutcome, models: [String] = []) {
        self.outcome = outcome
        self.models = models
    }
}

/// User-initiated connection test for API routes. Performs one GET to the
/// provider's model-list endpoint with a short timeout. Only structural
/// states and model ids are returned; response bodies and keys are never
/// shown or logged.
public enum ProviderProbe {
    public static func modelsURL(provider: SettingsStore.Provider, baseURL: String) -> URL? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedBase.isEmpty ? provider.defaultBaseURL : trimmedBase
        guard !base.isEmpty else { return nil }
        var normalized = base
        while normalized.hasSuffix("/") { normalized.removeLast() }
        let path: String
        switch provider {
        case .openai, .grok:
            path = normalized.hasSuffix("/models") ? normalized : normalized + "/models"
        case .anthropic:
            if normalized.hasSuffix("/models") {
                path = normalized
            } else if normalized.hasSuffix("/v1") {
                path = normalized + "/models"
            } else {
                path = normalized + "/v1/models"
            }
        case .gemini:
            path = normalized.hasSuffix("/models") ? normalized : normalized + "/models"
        default:
            return nil
        }
        return URL(string: path)
    }

    public static func makeRequest(provider: SettingsStore.Provider, baseURL: String, apiKey: String) -> URLRequest? {
        guard let url = modelsURL(provider: provider, baseURL: baseURL) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch provider {
        case .openai, .grok:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .gemini:
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        default:
            return nil
        }
        return request
    }

    /// Parses model ids from the provider's list shape without any logging.
    public static func parseModelIDs(provider: SettingsStore.Provider, data: Data) -> [String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var ids: [String] = []
        if provider == .gemini {
            guard let entries = root["models"] as? [[String: Any]] else { return nil }
            for entry in entries {
                guard let name = entry["name"] as? String else { continue }
                let stripped = name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
                if !stripped.isEmpty { ids.append(stripped) }
            }
        } else {
            guard let entries = root["data"] as? [[String: Any]] else { return nil }
            for entry in entries {
                if let id = entry["id"] as? String, !id.isEmpty { ids.append(id) }
            }
        }
        let unique = Set(ids)
        return Array(unique.sorted().prefix(500))
    }

    public static func classify(statusCode: Int) -> ProviderProbeOutcome {
        switch statusCode {
        case 200...299: return .ok(modelCount: 0)
        case 401, 403: return .unauthorized
        case 429: return .rateLimited
        case 400, 422: return .badRequest
        case 500...599: return .serverError
        default: return .serverError
        }
    }

    public static func validateConfiguration(
        provider: SettingsStore.Provider,
        baseURL: String,
        model: String,
        apiKey: String
    ) -> ProviderProbeOutcome? {
        if provider == .mock { return .mockReady }
        guard provider.needsKey else { return nil }
        if !ProviderURLValidator.validate(baseURL) { return .invalidURL }
        if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .missingKey }
        if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .missingModel }
        return nil
    }

    public static func testConnection(
        provider: SettingsStore.Provider,
        baseURL: String,
        model: String,
        apiKey: String
    ) async -> ProviderProbeResult {
        if let immediate = validateConfiguration(provider: provider, baseURL: baseURL, model: model, apiKey: apiKey) {
            return ProviderProbeResult(outcome: immediate)
        }
        guard let request = makeRequest(provider: provider, baseURL: baseURL, apiKey: apiKey) else {
            return ProviderProbeResult(outcome: .invalidURL)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 8
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ProviderProbeResult(outcome: .serverError)
            }
            if (200...299).contains(http.statusCode) {
                let models = parseModelIDs(provider: provider, data: data) ?? []
                return ProviderProbeResult(outcome: .ok(modelCount: models.count), models: models)
            }
            return ProviderProbeResult(outcome: classify(statusCode: http.statusCode))
        } catch let error as URLError {
            if error.code == .timedOut {
                return ProviderProbeResult(outcome: .timeout)
            }
            return ProviderProbeResult(outcome: .unreachable)
        } catch {
            return ProviderProbeResult(outcome: .unreachable)
        }
    }
}
