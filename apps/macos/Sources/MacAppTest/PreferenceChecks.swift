import Foundation
import MacKit

/// Checks for persisted user preferences that route existing actions: the
/// preferred discovered browser for URL opens and the production speech
/// backend router built from persisted voice preferences. All discovery and
/// opening is injected; no browser, Launch Services query, microphone or
/// Apple Speech framework is touched.
enum PreferenceChecks {
    @MainActor
    static func register() {
        check("preferences.browser.catalog") { try checkBrowserCatalog() }
        check("preferences.browser.routing") { try checkBrowserRouting() }
        check("preferences.browser.open") { try await checkBrowserOpen() }
        check("preferences.browser.persistence") { try checkBrowserPersistence() }
        check("preferences.voice.productionRouting") { try await checkVoiceProductionRouting() }
    }

    // MARK: - Browser discovery

    @MainActor
    private static func checkBrowserCatalog() throws {
        let alpha = URL(fileURLWithPath: "/Applications/Alpha.app", isDirectory: true)
        let alphaCopy = URL(fileURLWithPath: "/Volumes/Backup/Alpha.app", isDirectory: true)
        let beta = URL(fileURLWithPath: "/Applications/Beta.app", isDirectory: true)
        let anonymous = URL(fileURLWithPath: "/Applications/Unnamed Tool.app", isDirectory: true)
        let document = URL(fileURLWithPath: "/Applications/notes.txt", isDirectory: true)

        let identifiers: [String: String] = [
            alpha.path: "test.alpha",
            alphaCopy.path: "test.alpha",
            beta.path: "",
            document.path: "test.document",
        ]
        let names: [String: String] = [
            alpha.path: "Alpha",
            alphaCopy.path: "Duplicate Alpha",
            beta.path: "Beta",
            document.path: "Document",
        ]
        let handlers = BrowserCatalog.makeHandlers(
            applicationURLs: [beta, alpha, document, alphaCopy, anonymous],
            displayName: { names[$0.path] },
            bundleIdentifier: { identifiers[$0.path] }
        )

        try expectEqual(handlers.map(\.name), ["Alpha", "Beta", "Unnamed Tool"], "handlers are sorted by display name")
        try expectEqual(handlers.map(\.identifier), ["test.alpha", beta.path, anonymous.path], "bundle id or path identifies each handler")
        try expectEqual(handlers.first?.applicationURL, alpha.standardizedFileURL, "first handler keeps the first discovered bundle")
        try expectEqual(handlers[1].applicationURL, beta.standardizedFileURL, "bundle without an identifier falls back to its path")
        try expectEqual(handlers.map(\.id), handlers.map(\.identifier), "id is the persisted identifier")
        try expect(!handlers.contains(where: { $0.name == "Duplicate Alpha" }), "duplicate bundle identifiers are collapsed")
        try expect(!handlers.contains(where: { $0.name == "Document" }), "non-application candidates are ignored")

        let empty = BrowserCatalog.makeHandlers(
            applicationURLs: [alpha],
            displayName: { _ in nil },
            bundleIdentifier: { _ in nil }
        )
        try expectEqual(empty.count, 1, "missing metadata still yields a handler")
        try expectEqual(empty.first?.name, "Alpha", "missing display name falls back to the bundle file name")
        try expectEqual(empty.first?.identifier, alpha.standardizedFileURL.path, "missing bundle id falls back to the path")
        try expectEqual(BrowserCatalog.normalize("  test.alpha \n"), "test.alpha", "preference values are trimmed")
        try expectEqual(BrowserCatalog.normalize("   "), "", "blank preference is empty")
    }

    // MARK: - Browser routing

    @MainActor
    private static func checkBrowserRouting() throws {
        let first = BrowserHandler(
            identifier: "test.first",
            name: "First",
            applicationURL: URL(fileURLWithPath: "/Applications/First.app", isDirectory: true)
        )
        let second = BrowserHandler(
            identifier: "test.second",
            name: "Second",
            applicationURL: URL(fileURLWithPath: "/Applications/Second.app", isDirectory: true)
        )
        let handlers = [first, second]

        try expectEqual(
            BrowserRouter.destination(preferredIdentifier: "", handlers: handlers),
            .systemDefault,
            "empty preference uses the system default"
        )
        try expectEqual(
            BrowserRouter.destination(preferredIdentifier: "   ", handlers: handlers),
            .systemDefault,
            "blank preference uses the system default"
        )
        try expectEqual(
            BrowserRouter.destination(preferredIdentifier: "test.second", handlers: handlers),
            .application(second),
            "a discovered handler is selected"
        )
        try expectEqual(
            BrowserRouter.destination(preferredIdentifier: "  test.first  ", handlers: handlers),
            .application(first),
            "preference is trimmed before matching"
        )
        try expectEqual(
            BrowserRouter.destination(preferredIdentifier: "test.removed", handlers: handlers),
            .systemDefault,
            "a stale preference falls back to the system default"
        )
        try expectEqual(
            BrowserRouter.destination(preferredIdentifier: "test.first", handlers: []),
            .systemDefault,
            "no discovered handlers means the system default"
        )
    }

    // MARK: - Browser opening

    @MainActor
    private static func checkBrowserOpen() async throws {
        let link = try require(URL(string: "https://example.com/path?q=1"), "test link")
        let handler = BrowserHandler(
            identifier: "test.preferred",
            name: "Preferred",
            applicationURL: URL(fileURLWithPath: "/Applications/Preferred.app", isDirectory: true)
        )
        let handlers = [handler]

        var systemURLs: [URL] = []
        var applicationURLs: [(link: URL, application: URL)] = []
        var opened = await BrowserOpen.open(
            url: link,
            preferredIdentifier: "",
            handlers: handlers,
            usingSystem: { url in
                systemURLs.append(url)
                return true
            },
            usingApplication: { url, application in
                applicationURLs.append((url, application))
                return true
            }
        )
        try expect(opened, "system default open succeeds")
        try expectEqual(systemURLs, [link], "system opener receives the link")
        try expect(applicationURLs.isEmpty, "system default path never targets an app")

        systemURLs = []
        applicationURLs = []
        opened = await BrowserOpen.open(
            url: link,
            preferredIdentifier: "test.preferred",
            handlers: handlers,
            usingSystem: { url in
                systemURLs.append(url)
                return true
            },
            usingApplication: { url, application in
                applicationURLs.append((url, application))
                return true
            }
        )
        try expect(opened, "preferred handler open succeeds")
        try expectEqual(applicationURLs.count, 1, "preferred opener called once")
        try expectEqual(applicationURLs.first?.link, link, "preferred opener receives the requested link")
        try expectEqual(applicationURLs.first?.application, handler.applicationURL, "preferred opener receives the discovered application")
        try expect(systemURLs.isEmpty, "preferred success does not also call the system opener")

        systemURLs = []
        applicationURLs = []
        opened = await BrowserOpen.open(
            url: link,
            preferredIdentifier: "test.preferred",
            handlers: handlers,
            usingSystem: { url in
                systemURLs.append(url)
                return true
            },
            usingApplication: { url, application in
                applicationURLs.append((url, application))
                return false
            }
        )
        try expect(opened, "failed preferred handler falls back to the system default")
        try expectEqual(applicationURLs.count, 1, "preferred opener was attempted once")
        try expectEqual(systemURLs, [link], "fallback opens the same link with the system default")

        systemURLs = []
        applicationURLs = []
        opened = await BrowserOpen.open(
            url: link,
            preferredIdentifier: "test.removed",
            handlers: handlers,
            usingSystem: { url in
                systemURLs.append(url)
                return true
            },
            usingApplication: { url, application in
                applicationURLs.append((url, application))
                return true
            }
        )
        try expect(opened, "stale preference still opens through the system default")
        try expect(applicationURLs.isEmpty, "stale preference never guesses a handler")
        try expectEqual(systemURLs, [link], "stale preference passes the link to the system default")

        let bothFailed = await BrowserOpen.open(
            url: link,
            preferredIdentifier: "test.preferred",
            handlers: handlers,
            usingSystem: { _ in false },
            usingApplication: { _, _ in false }
        )
        try expect(!bothFailed, "open reports failure when neither handler can open the link")
    }

    // MARK: - Browser preference persistence

    @MainActor
    private static func checkBrowserPersistence() throws {
        let suiteName = "mac.preferences.browser.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("could not create temporary UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secrets = FakeSecretStore()

        try expectEqual(SettingsDefaultsKey.preferredBrowser, "mac.preferredBrowser", "preferred browser defaults key")
        let fresh = SettingsStore(defaults: defaults, secrets: secrets)
        try expectEqual(fresh.preferredBrowser, "", "fresh store uses the system default browser")
        try expect(!fresh.configureMessage().keys.contains("preferred_browser"), "browser preference stays out of engine configure")

        fresh.preferredBrowser = "  test.second  "
        fresh.save()
        try expectEqual(defaults.string(forKey: "mac.preferredBrowser"), "test.second", "selected handler identifier is persisted trimmed")

        let reloaded = SettingsStore(defaults: defaults, secrets: secrets)
        try expectEqual(reloaded.preferredBrowser, "test.second", "preferred browser reloads from defaults")
        try expect(!reloaded.configureMessage().keys.contains("preferred_browser"), "reloaded preference stays out of engine configure")

        reloaded.preferredBrowser = ""
        reloaded.save()
        try expectEqual(defaults.string(forKey: "mac.preferredBrowser"), "", "system default clears the persisted identifier")
        let cleared = SettingsStore(defaults: defaults, secrets: secrets)
        try expectEqual(cleared.preferredBrowser, "", "cleared preference reloads as system default")

        defaults.set("  mac.preferredBrowser.stale  ", forKey: "mac.preferredBrowser")
        let legacy = SettingsStore(defaults: defaults, secrets: secrets)
        try expectEqual(legacy.preferredBrowser, "mac.preferredBrowser.stale", "stored identifiers are trimmed on load")
    }

    // MARK: - Production voice routing

    @MainActor
    private static func checkVoiceProductionRouting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-preferences-voice-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("preference-check-speech-pack".utf8)
        let downloadURL = try require(URL(string: "https://example.com/preference-check.bin"), "pack download URL")
        let pack = SpeechModelPack(
            id: "preference-pack",
            name: "Preference Pack",
            version: "1.0.0",
            language: "en-US",
            approxBytes: Int64(payload.count),
            sha256: SpeechModelSha.sha256Hex(of: payload),
            downloadURL: downloadURL,
            license: "MIT",
            runtime: "command",
            runner: "runner.sh",
            runnerArgs: [],
            sampleRate: 16_000,
            wireProtocol: "jsonl"
        )
        let installer = SpeechModelInstaller(
            directory: root,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        _ = try await installer.install(pack) { _ in }
        let runner = root.appendingPathComponent("preference-pack").appendingPathComponent("runner.sh")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: runner)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runner.path)

        let suiteName = "mac.preferences.voice.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("could not create temporary UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try expectEqual(VoicePreferenceKey.speechEngine, "mac.speechEnginePreference", "speech engine defaults key")

        // The production listening path reads VoicePreferences from the same
        // defaults suite the settings picker writes through @AppStorage.
        let automatic = VoicePreferences(defaults: defaults)
        try expectEqual(automatic.speechEngine, .automatic, "fresh preferences are automatic")
        let automaticRouter = VoiceController.makeBackendRouter(
            preferences: automatic,
            installer: installer,
            localeIdentifier: "en-US",
            appleOnDeviceAvailable: true
        )
        try expectEqual(automaticRouter.select().backend, .appleOnDevice, "automatic prefers Apple even with a runnable pack")

        VoicePreferences(speechEngine: .modelPack).save(to: defaults)
        let persistedPack = VoicePreferences(defaults: defaults)
        try expectEqual(persistedPack.speechEngine, .modelPack, "explicit pack preference persists")
        let packRouter = VoiceController.makeBackendRouter(
            preferences: persistedPack,
            installer: installer,
            localeIdentifier: "en-US",
            appleOnDeviceAvailable: true
        )
        let packSelection = packRouter.select()
        try expectEqual(packSelection.backend, .modelPack, "production router honors the persisted pack preference over Apple")
        try expectEqual(packSelection.pack?.id, "preference-pack", "the installed compatible pack is selected")
        try expectEqual(packRouter.status().loadedBackend, .modelPack, "status reports the pack as loaded")
        try expectEqual(packRouter.status().activeBackend, nil, "selection alone does not mark the pack active")

        VoicePreferences(speechEngine: .appleOnDevice).save(to: defaults)
        let persistedApple = VoicePreferences(defaults: defaults)
        try expectEqual(persistedApple.speechEngine, .appleOnDevice, "explicit Apple preference persists")
        let appleRouter = VoiceController.makeBackendRouter(
            preferences: persistedApple,
            installer: installer,
            localeIdentifier: "en-US",
            appleOnDeviceAvailable: true
        )
        try expectEqual(appleRouter.select().backend, .appleOnDevice, "production router selects Apple when available")

        let missingAppleRouter = VoiceController.makeBackendRouter(
            preferences: persistedApple,
            installer: installer,
            localeIdentifier: "en-US",
            appleOnDeviceAvailable: false
        )
        let missingApple = missingAppleRouter.select()
        try expect(missingApple.backend == nil, "explicit Apple preference never silently selects an installed pack")
        try expectEqual(missingApple.reason, .appleOnDeviceUnavailable, "missing Apple reports the explicit reason")

        // An unknown stored value recovers to automatic, matching the settings
        // picker fallback, and still routes through the production helper.
        defaults.set("not-a-speech-engine", forKey: VoicePreferenceKey.speechEngine)
        let recovered = VoicePreferences(defaults: defaults)
        try expectEqual(recovered.speechEngine, .automatic, "unknown stored engine recovers to automatic")
        let recoveredRouter = VoiceController.makeBackendRouter(
            preferences: recovered,
            installer: installer,
            localeIdentifier: "en-US",
            appleOnDeviceAvailable: true
        )
        try expectEqual(recoveredRouter.select().backend, .appleOnDevice, "recovered automatic preference selects Apple")
    }
}
