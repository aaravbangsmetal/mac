import Foundation
import MacKit

/// Deterministic checks for provider routes, per-provider profile isolation,
/// on-demand probe request construction and CLI readiness helpers. No network,
/// no real Keychain and no user data.
enum ProviderChecks {
    @MainActor
    static func register() {
        check("providers.catalog.routes") {
            let expected: [String] = [
                "openai", "anthropic", "gemini", "grok", "mock",
                "codex", "claude", "opencode", "cursor", "kiro",
                "antigravity", "pi", "freebuff",
            ]
            try expectEqual(SettingsStore.Provider.allCases.map(\.rawValue), expected, "provider picker order")

            let openai = SettingsStore.Provider.openai
            try expect(openai.needsKey && !openai.isCLI, "openai is an API route with a key")
            try expectEqual(openai.defaultBaseURL, "https://api.openai.com/v1", "openai default base")
            try expect(openai.capabilities.images && openai.capabilities.tools, "openai capabilities")
            try expectEqual(openai.capabilities.desktopTools, .full, "openai desktop tools")
            try expectEqual(openai.verification, .testedAdapter, "openai verification")

            let gemini = SettingsStore.Provider.gemini
            try expect(gemini.needsKey, "gemini needs a key")
            try expectEqual(gemini.defaultBaseURL, "https://generativelanguage.googleapis.com/v1beta", "gemini base")
            try expect(gemini.capabilities.images && gemini.capabilities.tools, "gemini capabilities")

            let grok = SettingsStore.Provider.grok
            try expect(grok.needsKey, "grok needs a key")
            try expectEqual(grok.defaultBaseURL, "https://api.x.ai/v1", "grok base")

            for id in ["codex", "claude", "opencode"] {
                let route = try require(SettingsStore.Provider(rawValue: id), "\(id) route exists")
                try expect(route.isCLI && !route.needsKey, "\(id) is a keyless CLI route")
                try expectEqual(route.verification, .testedAdapter, "\(id) is tested")
                try expect(route.capabilities.tools, "\(id) supports tool calls")
                try expectEqual(route.capabilities.desktopTools, .full, "\(id) full desktop tools")
                try expect(!route.capabilities.images, "\(id) has no image input")
                try expectEqual(route.defaultBaseURL, "", "\(id) has no base URL")
            }
            try expectEqual(SettingsStore.Provider.codex.cliCommand, "codex", "codex command")
            try expectEqual(SettingsStore.Provider.codex.cliProtocol, "app-server", "codex protocol")
            try expectEqual(SettingsStore.Provider.claude.cliCommand, "claude", "claude command")
            try expectEqual(SettingsStore.Provider.claude.cliProtocol, "stream-json", "claude protocol")
            try expectEqual(SettingsStore.Provider.opencode.cliCommand, "opencode", "opencode command")
            try expectEqual(SettingsStore.Provider.opencode.cliProtocol, "acp", "opencode protocol")

            let generic: [(SettingsStore.Provider, String, String)] = [
                (.cursor, "cursor-agent", "stream-json"),
                (.kiro, "kiro-cli", "acp"),
                (.antigravity, "antigravity", "acp"),
                (.pi, "pi", "stream-json"),
                (.freebuff, "freebuff", "stream-json"),
            ]
            for (route, command, proto) in generic {
                try expect(route.isCLI && !route.needsKey, "\(route.rawValue) is keyless CLI")
                try expectEqual(route.cliCommand, command, "\(route.rawValue) default command")
                try expectEqual(route.cliProtocol, proto, "\(route.rawValue) default protocol")
                try expectEqual(route.verification, .genericUnverified, "\(route.rawValue) unverified")
                try expect(!route.capabilities.tools, "\(route.rawValue) has no Mac tools")
                try expectEqual(route.capabilities.desktopTools, .textOnly, "\(route.rawValue) is text only")
            }

            try expect(!SettingsStore.Provider.mock.needsKey, "mock needs no key")
            try expect(!SettingsStore.Provider.mock.isCLI, "mock is not a CLI route")
            try expectEqual(SettingsStore.Provider.mock.defaultBaseURL, "", "mock has no endpoint")
            try expectEqual(SettingsStore.Provider.mock.capabilities.desktopTools, .full, "mock supports tool calls")

            // Every title localizes without falling back to the raw key.
            for language in AppLanguage.allCases {
                for provider in SettingsStore.Provider.allCases {
                    let text = L10n.translation(for: provider.titleKey, language: language)
                    try expect(!text.isEmpty, "\(language.rawValue).\(provider.rawValue) title is empty")
                    try expect(text != provider.titleKey.rawValue, "\(language.rawValue).\(provider.rawValue) falls back to key")
                }
            }
        }

        check("providers.settings.isolation") {
            let suiteName = "mac.providers.test.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw CheckFailure("could not create temporary defaults")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let secrets = FakeSecretStore()
            let store = SettingsStore(defaults: defaults, secrets: secrets)

            // OpenAI profile: own endpoint, model, recent models and key.
            store.provider = "openai"
            store.baseURL = "http://127.0.0.1:11434/v1"
            store.model = "openai-model-a"
            try expect(store.saveKey("openai-placeholder"), "save openai key")
            store.save()
            store.rememberModel("openai-model-b")
            try expectEqual(store.recentModels, ["openai-model-b", "openai-model-a"], "openai remembers recent models")
            store.setDiscoveredModels(["openai-discovered"], for: "openai")

            // Switching to Anthropic must not reuse OpenAI's endpoint, model,
            // recent model list or key.
            store.provider = "anthropic"
            store.providerDidChange(from: "openai", to: "anthropic")
            try expectEqual(store.baseURL, "https://api.anthropic.com", "anthropic endpoint isolated")
            try expectEqual(store.model, "", "anthropic model starts empty")
            try expectEqual(store.apiKey, "", "anthropic key isolated")
            try expect(!store.hasKey, "anthropic has no key yet")
            try expect(store.recentModels.isEmpty, "anthropic recent models empty")
            try expect(store.modelSuggestions(for: "anthropic").isEmpty, "anthropic suggestions isolated")
            try expect(!store.modelSuggestions(for: "anthropic").contains("openai-model-a"), "no openai model leaks")

            store.baseURL = "https://anthropic.example.test"
            store.model = "anthropic-model"
            try expect(store.saveKey("anthropic-placeholder"), "save anthropic key")
            store.save()
            store.setDiscoveredModels(["anthropic-discovered"], for: "anthropic")

            // Gemini profile stays clean even after two providers were edited.
            store.provider = "gemini"
            store.providerDidChange(from: "anthropic", to: "gemini")
            try expectEqual(store.baseURL, "https://generativelanguage.googleapis.com/v1beta", "gemini endpoint default")
            try expectEqual(store.model, "", "gemini model starts empty")
            try expectEqual(store.apiKey, "", "gemini key isolated")
            try expect(store.recentModels.isEmpty, "gemini recent models empty")
            try expect(store.modelSuggestions(for: "gemini").isEmpty, "gemini suggestions isolated")
            store.model = "gemini-model"
            store.save()

            // Switching back restores each provider's own profile and key.
            store.provider = "openai"
            store.providerDidChange(from: "gemini", to: "openai")
            try expectEqual(store.baseURL, "http://127.0.0.1:11434/v1", "openai endpoint restored")
            try expectEqual(store.model, "openai-model-a", "openai model restored")
            try expectEqual(store.apiKey, "openai-placeholder", "openai key restored")
            try expect(store.modelSuggestions(for: "openai").contains("openai-model-a"), "openai remembered model")
            try expect(store.modelSuggestions(for: "openai").contains("openai-discovered"), "openai discovered model")
            try expect(!store.modelSuggestions(for: "openai").contains("anthropic-model"), "anthropic model does not leak")

            store.provider = "anthropic"
            store.providerDidChange(from: "openai", to: "anthropic")
            try expectEqual(store.baseURL, "https://anthropic.example.test", "anthropic custom endpoint restored")
            try expectEqual(store.model, "anthropic-model", "anthropic model restored")
            try expectEqual(store.apiKey, "anthropic-placeholder", "anthropic key restored")

            // CLI profile fields never leak across CLI routes either.
            store.provider = "codex"
            store.providerDidChange(from: "anthropic", to: "codex")
            try expectEqual(store.baseURL, "", "codex has no endpoint")
            try expectEqual(store.cliCommand, "", "codex command override starts empty")
            try expectEqual(store.cliProtocol, "", "codex protocol override starts empty")
            try expectEqual(store.apiKey, "", "codex has no key")
            store.cliCommand = "/opt/codex"
            store.model = "codex-model"
            store.save()

            store.provider = "cursor"
            store.providerDidChange(from: "codex", to: "cursor")
            try expectEqual(store.cliCommand, "", "cursor does not see codex command")
            try expectEqual(store.cliProtocol, "", "cursor protocol default")
            try expectEqual(store.model, "", "cursor model isolated")
            store.cliCommand = "/opt/cursor-agent"
            store.cliProtocol = "acp"
            store.save()

            store.provider = "codex"
            store.providerDidChange(from: "cursor", to: "codex")
            try expectEqual(store.cliCommand, "/opt/codex", "codex command restored")
            try expectEqual(store.model, "codex-model", "codex model restored")
            try expectEqual(store.cliProtocol, "", "codex protocol stays default")

            // Reload from defaults keeps profiles isolated.
            let reloaded = SettingsStore(defaults: defaults, secrets: secrets)
            try expectEqual(reloaded.provider, "codex", "provider persisted")
            try expectEqual(reloaded.cliCommand, "/opt/codex", "CLI command persisted per profile")
            reloaded.provider = "cursor"
            reloaded.providerDidChange(from: "codex", to: "cursor")
            try expectEqual(reloaded.cliCommand, "/opt/cursor-agent", "cursor command persisted")
            try expectEqual(reloaded.cliProtocol, "acp", "cursor protocol persisted")
            try expectEqual(reloaded.apiKey, "", "cursor has no key")
            reloaded.provider = "openai"
            reloaded.providerDidChange(from: "cursor", to: "openai")
            try expectEqual(reloaded.apiKey, "openai-placeholder", "openai key persisted")
            try expectEqual(reloaded.model, "openai-model-a", "openai model persisted")
        }

        check("providers.settings.configure-scoping") {
            let suiteName = "mac.providers.configure.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw CheckFailure("could not create temporary defaults")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let secrets = FakeSecretStore()
            let store = SettingsStore(defaults: defaults, secrets: secrets)

            // No overrides: the message keeps the original seven fields.
            store.provider = "anthropic"
            store.baseURL = "https://api.anthropic.com"
            store.model = "m"
            store.apiKey = "k"
            let plain = store.configureMessage()
            try expectEqual(
                Set(plain.keys),
                Set([
                    "type", "provider", "base_url", "model", "api_key", "language", "speak",
                    "cli_command", "cli_protocol", "fallback_provider", "fallback_model",
                    "fallback_base_url", "fallback_api_key",
                ]),
                "plain configure fields"
            )
            try expectEqual(plain["cli_command"] as? String, "", "no cli_command override clears")
            try expectEqual(plain["fallback_provider"] as? String, "", "no fallback clears")

            // Fallback adds its own endpoint, model and key, never the primary key.
            try expect(store.saveKey("primary-placeholder"), "save primary key")
            store.provider = "openai"
            store.providerDidChange(from: "anthropic", to: "openai")
            store.baseURL = "https://api.openai.com/v1"
            store.model = "primary-model"
            try expect(store.saveKey("primary-placeholder-2"), "save openai key")
            store.provider = "anthropic"
            store.providerDidChange(from: "openai", to: "anthropic")
            try expect(store.saveKey("primary-placeholder-3"), "save anthropic key")
            store.fallbackProvider = "gemini"
            store.fallbackModel = "gemini-2.5-flash"
            let withFallback = store.configureMessage()
            try expectEqual(withFallback["provider"] as? String, "anthropic", "primary provider")
            try expectEqual(withFallback["api_key"] as? String, "primary-placeholder-3", "primary key unchanged")
            try expectEqual(withFallback["fallback_provider"] as? String, "gemini", "fallback provider")
            try expectEqual(withFallback["fallback_model"] as? String, "gemini-2.5-flash", "fallback model")
            try expectEqual(withFallback["fallback_base_url"] as? String, "https://generativelanguage.googleapis.com/v1beta", "fallback default endpoint")
            try expectEqual(withFallback["fallback_api_key"] as? String, "", "fallback key is not borrowed from primary")

            // Gemini gets its own key; fallback then carries that key.
            store.provider = "gemini"
            store.providerDidChange(from: "anthropic", to: "gemini")
            store.model = "gemini-2.5-flash"
            try expect(store.saveKey("gemini-placeholder"), "save gemini key")
            store.provider = "anthropic"
            store.providerDidChange(from: "gemini", to: "anthropic")
            let withKey = store.configureMessage()
            try expectEqual(withKey["fallback_api_key"] as? String, "gemini-placeholder", "fallback uses its own stored key")

            // CLI overrides are sent only when set.
            store.provider = "cursor"
            store.providerDidChange(from: "anthropic", to: "cursor")
            let cliPlain = store.configureMessage()
            try expectEqual(cliPlain["cli_command"] as? String, "", "empty cli_command clears override")
            try expectEqual(cliPlain["cli_protocol"] as? String, "", "empty cli_protocol clears override")
            try expectEqual(cliPlain["fallback_provider"] as? String, "", "empty fallback clears old fallback")
            store.cliCommand = "/opt/cursor-agent"
            store.cliProtocol = "acp"
            let cliOverridden = store.configureMessage()
            try expectEqual(cliOverridden["cli_command"] as? String, "/opt/cursor-agent", "cli_command override")
            try expectEqual(cliOverridden["cli_protocol"] as? String, "acp", "cli_protocol override")
        }

        check("providers.url-validation") {
            try expect(ProviderURLValidator.validate(""), "empty base uses default")
            try expect(ProviderURLValidator.validate("https://api.openai.com/v1"), "https")
            try expect(ProviderURLValidator.validate("https://example.test:8443/v1"), "https with port")
            try expect(ProviderURLValidator.validate("http://127.0.0.1:11434/v1"), "loopback v4")
            try expect(ProviderURLValidator.validate("http://localhost:1234/v1"), "loopback name")
            try expect(ProviderURLValidator.validate("http://[::1]:8080/v1"), "loopback v6")
            try expect(!ProviderURLValidator.validate("http://api.openai.com/v1"), "remote http rejected")
            try expect(!ProviderURLValidator.validate("http://192.168.1.10:8000/v1"), "lan http rejected")
            try expect(!ProviderURLValidator.validate("ftp://example.com"), "ftp rejected")
            try expect(!ProviderURLValidator.validate("api.openai.com/v1"), "missing scheme rejected")
            try expect(!ProviderURLValidator.validate("https://"), "missing host rejected")
            try expect(!ProviderURLValidator.validate("https://example.com/v1\r\nX: y"), "control characters rejected")
            try expect(!ProviderURLValidator.validate("https://example.com/v1 "), "trailing space rejected")
        }

        check("providers.probe.request-and-parse") {
            try expectEqual(
                ProviderProbe.modelsURL(provider: .openai, baseURL: "")?.absoluteString,
                "https://api.openai.com/v1/models",
                "openai models url"
            )
            try expectEqual(
                ProviderProbe.modelsURL(provider: .grok, baseURL: "")?.absoluteString,
                "https://api.x.ai/v1/models",
                "grok models url"
            )
            try expectEqual(
                ProviderProbe.modelsURL(provider: .anthropic, baseURL: "")?.absoluteString,
                "https://api.anthropic.com/v1/models",
                "anthropic models url"
            )
            try expectEqual(
                ProviderProbe.modelsURL(provider: .anthropic, baseURL: "https://proxy.test/v1/")?.absoluteString,
                "https://proxy.test/v1/models",
                "anthropic custom v1 models url"
            )
            try expectEqual(
                ProviderProbe.modelsURL(provider: .gemini, baseURL: "http://127.0.0.1:8080/v1beta/")?.absoluteString,
                "http://127.0.0.1:8080/v1beta/models",
                "gemini custom models url"
            )

            let openaiRequest = try require(
                ProviderProbe.makeRequest(provider: .openai, baseURL: "", apiKey: "placeholder-key"),
                "openai request"
            )
            try expectEqual(openaiRequest.value(forHTTPHeaderField: "Authorization"), "Bearer placeholder-key", "openai bearer header")
            try expectEqual(openaiRequest.httpMethod, "GET", "probe method")
            try expect(openaiRequest.timeoutInterval <= 8, "probe has a short timeout")

            let anthropicRequest = try require(
                ProviderProbe.makeRequest(provider: .anthropic, baseURL: "", apiKey: "anthropic-placeholder"),
                "anthropic request"
            )
            try expectEqual(anthropicRequest.value(forHTTPHeaderField: "x-api-key"), "anthropic-placeholder", "anthropic key header")
            try expectEqual(anthropicRequest.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01", "anthropic version header")

            let geminiRequest = try require(
                ProviderProbe.makeRequest(provider: .gemini, baseURL: "", apiKey: "gemini-placeholder"),
                "gemini request"
            )
            try expectEqual(geminiRequest.value(forHTTPHeaderField: "x-goog-api-key"), "gemini-placeholder", "gemini key header")
            try expect(!(geminiRequest.url?.absoluteString.contains("gemini-placeholder") ?? false), "gemini key is not in the URL")
            try expectEqual(geminiRequest.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models", "gemini models url")

            let openaiBody = Data("{\"data\":[{\"id\":\"m-b\"},{\"id\":\"m-a\"},{\"id\":\"m-a\"}]}".utf8)
            try expectEqual(ProviderProbe.parseModelIDs(provider: .openai, data: openaiBody), ["m-a", "m-b"], "openai model ids sorted and deduped")
            let geminiBody = Data("{\"models\":[{\"name\":\"models/gemini-2.5-pro\"},{\"name\":\"models/gemini-2.5-flash\"}]}".utf8)
            try expectEqual(ProviderProbe.parseModelIDs(provider: .gemini, data: geminiBody), ["gemini-2.5-flash", "gemini-2.5-pro"], "gemini model ids")
            try expect(ProviderProbe.parseModelIDs(provider: .openai, data: Data("nope".utf8)) == nil, "invalid json rejected")
            try expect(ProviderProbe.parseModelIDs(provider: .gemini, data: Data("{\"data\":[]}".utf8)) == nil, "wrong shape rejected")

            try expectEqual(ProviderProbe.classify(statusCode: 200), .ok(modelCount: 0), "2xx ok")
            try expectEqual(ProviderProbe.classify(statusCode: 401), .unauthorized, "401 unauthorized")
            try expectEqual(ProviderProbe.classify(statusCode: 403), .unauthorized, "403 unauthorized")
            try expectEqual(ProviderProbe.classify(statusCode: 429), .rateLimited, "429 throttled")
            try expectEqual(ProviderProbe.classify(statusCode: 503), .serverError, "503 server")
            try expectEqual(ProviderProbe.classify(statusCode: 400), .badRequest, "400 bad request")

            try expectEqual(ProviderProbe.validateConfiguration(provider: .mock, baseURL: "", model: "", apiKey: ""), .mockReady, "mock ready")
            try expectEqual(ProviderProbe.validateConfiguration(provider: .openai, baseURL: "", model: "m", apiKey: ""), .missingKey, "missing key first")
            try expectEqual(ProviderProbe.validateConfiguration(provider: .openai, baseURL: "", model: "", apiKey: "k"), .missingModel, "missing model")
            try expectEqual(ProviderProbe.validateConfiguration(provider: .openai, baseURL: "http://remote.example/v1", model: "m", apiKey: "k"), .invalidURL, "invalid url")
            try expect(ProviderProbe.validateConfiguration(provider: .openai, baseURL: "", model: "m", apiKey: "k") == nil, "valid configuration has no immediate error")
        }

        check("providers.cli.probe.helpers") {
            let executable: (String) -> Bool = { path in
                path == "/usr/local/bin/codex" || path == "/opt/tools/cursor-agent"
            }
            try expectEqual(
                CLIProbe.resolveExecutable(command: "codex", pathEnv: "/missing:/usr/local/bin:/usr/bin", isExecutable: executable),
                "/usr/local/bin/codex",
                "PATH lookup finds first executable"
            )
            try expectEqual(
                CLIProbe.resolveExecutable(command: "cursor-agent", pathEnv: "/usr/bin:/opt/tools", isExecutable: executable),
                "/opt/tools/cursor-agent",
                "PATH lookup finds generic command"
            )
            try expect(CLIProbe.resolveExecutable(command: "codex", pathEnv: "/usr/bin", isExecutable: executable) == nil, "missing command is nil")
            try expectEqual(
                CLIProbe.resolveExecutable(command: "/opt/tools/cursor-agent", pathEnv: "", isExecutable: executable),
                "/opt/tools/cursor-agent",
                "absolute path override"
            )
            try expect(CLIProbe.resolveExecutable(command: "  ", pathEnv: "/usr/bin", isExecutable: executable) == nil, "blank command is nil")

            try expectEqual(CLIProbe.parseVersion("\n  2.4.1 (build 9)  \nmore"), "2.4.1 (build 9)", "first non-empty version line")
            try expect(CLIProbe.parseVersion("   \n\t") == nil, "blank version is nil")
            let longVersion = String(repeating: "a", count: 200)
            try expectEqual(CLIProbe.parseVersion(longVersion)?.count, 80, "version is bounded")
            try expectEqual(CLIProbe.parseVersion("v1\u{0}2"), "v12", "control characters stripped")

            try expectEqual(CLIProbe.signInArguments(for: "codex"), ["login", "status"], "codex status command")
            try expect(CLIProbe.signInArguments(for: "claude") == nil, "other CLIs stay unknown")
            try expectEqual(CLIProbe.parseSignIn(routeID: "codex", exitCode: 0, output: "Logged in as someone@example.test\n"), .signedIn(label: "Logged in as someone@example.test"), "signed in label")
            try expectEqual(CLIProbe.parseSignIn(routeID: "codex", exitCode: 1, output: "Not logged in"), .signedOut, "signed out detection")
            try expectEqual(CLIProbe.parseSignIn(routeID: "codex", exitCode: 1, output: "some other error"), .unknown, "unknown sign-in")
            try expectEqual(CLIProbe.parseSignIn(routeID: "claude", exitCode: 0, output: "ok"), .unknown, "others stay unknown")
        }

        check("providers.cli.probe.missing-binary") {
            let result = await CLIProbe.probe(routeID: "codex", command: "mac-test-missing-cli-\(UUID().uuidString)")
            try expect(!result.installed, "missing binary is reported not installed")
            try expect(result.path == nil, "missing binary has no path")
            try expectEqual(result.signIn, .unknown, "missing binary has unknown sign-in")
        }

        check("providers.cli.probe.installed-binary") {
            // /usr/bin/true exists on macOS and exits immediately; this only
            // proves the bounded probe reports presence without touching the
            // network and never hangs.
            let result = await CLIProbe.probe(routeID: "claude", command: "/usr/bin/true")
            try expect(result.installed, "existing executable is installed")
            try expectEqual(result.signIn, .unknown, "routes without a status command stay unknown")
        }
    }
}
