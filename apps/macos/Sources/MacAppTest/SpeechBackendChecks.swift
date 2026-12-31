import Foundation
import MacKit

/// Checks for streamed local speech model packs: extended manifest fields,
/// pre-roll buffering, the child-process JSON-lines backend, backend routing
/// status, corrupt pack rejection and fallback when a pack is removed.
/// Runs deterministic shell fixtures only; no microphone, network or Apple
/// Speech recognition is used.
enum SpeechBackendChecks {
    @MainActor
    static func register() {
        check("speech.manifest.runnerFields") { try await checkManifestRunnerFields() }
        check("speech.preroll") { try await checkPreRoll() }
        check("speech.backend.localPack") { try await checkLocalPackSuccessAndPreRoll() }
        check("speech.backend.resample") { try await checkLocalPackResample() }
        check("speech.backend.errors") { try await checkLocalPackErrors() }
        check("speech.backend.timeoutAndCancel") { try await checkLocalPackTimeoutAndCancel() }
        check("speech.backend.corruptPack") { try await checkCorruptPackNeverActivates() }
        check("speech.backend.router") { try await checkRouter() }
    }

    // MARK: - Manifest fields

    @MainActor
    private static func checkManifestRunnerFields() async throws {
        var dictionary = basePackDictionary(id: "voice-runner")
        dictionary["runtime"] = "command"
        dictionary["runner"] = "bin/runner"
        dictionary["runner_args"] = ["--model", "model.bin"]
        dictionary["sample_rate"] = 16_000
        dictionary["protocol"] = "jsonl"
        let data = try manifestData([dictionary])
        let manifest = try SpeechModelManifestLoader.parse(data)
        let pack = try require(manifest.models.first, "pack")
        try expectEqual(pack.runtime, "command", "runtime parsed")
        try expectEqual(pack.runner, "bin/runner", "runner parsed")
        try expectEqual(pack.runnerArgs, ["--model", "model.bin"], "runner_args parsed")
        try expectEqual(pack.sampleRate, 16_000, "sample_rate parsed")
        try expectEqual(pack.wireProtocol, "jsonl", "protocol parsed")
        try expect(pack.supportsStreaming, "runner pack supports streaming")
        try expectEqual(pack.effectiveSampleRate, 16_000, "effective sample rate")
        let encoded = try JSONEncoder().encode(pack)
        let decoded = try JSONDecoder().decode(SpeechModelPack.self, from: encoded)
        try expectEqual(decoded, pack, "pack round-trips with runner fields")

        // A legacy pack without a runtime stays valid but is not runnable.
        let legacy = try SpeechModelManifestLoader.parse(try manifestData([basePackDictionary(id: "legacy-pack")]))
        let legacyPack = try require(legacy.models.first, "legacy pack")
        try expect(legacyPack.runtime == nil, "legacy runtime is nil")
        try expect(!legacyPack.supportsStreaming, "legacy pack does not stream")
        try expectEqual(legacyPack.effectiveSampleRate, 16_000, "default runner sample rate")

        // Runtime omitted means default.
        var defaultRate = dictionary
        defaultRate.removeValue(forKey: "sample_rate")
        defaultRate.removeValue(forKey: "protocol")
        let defaultRatePack = try require(
            try SpeechModelManifestLoader.parse(try manifestData([defaultRate])).models.first,
            "default rate pack"
        )
        try expectEqual(defaultRatePack.effectiveSampleRate, 16_000, "missing sample_rate defaults to 16 kHz")
        try expectEqual(defaultRatePack.wireProtocol, nil, "missing protocol stays nil and defaults to jsonl")
        try expect(defaultRatePack.supportsStreaming, "nil protocol defaults to jsonl")

        var badRuntime = dictionary
        badRuntime["runtime"] = "python"
        try await expectInvalid("unsupported runtime", [badRuntime])
        var missingRunner = dictionary
        missingRunner.removeValue(forKey: "runner")
        try await expectInvalid("command runtime needs runner", [missingRunner])
        var traversal = dictionary
        traversal["runner"] = "../escape"
        try await expectInvalid("traversal runner", [traversal])
        var absolute = dictionary
        absolute["runner"] = "/bin/sh"
        try await expectInvalid("absolute runner", [absolute])
        var dotComponent = dictionary
        dotComponent["runner"] = "bin/../runner"
        try await expectInvalid("dot-dot component", [dotComponent])
        var manyArgs = dictionary
        manyArgs["runner_args"] = Array(repeating: "arg", count: 33)
        try await expectInvalid("too many runner args", [manyArgs])
        var longArg = dictionary
        longArg["runner_args"] = [String(repeating: "a", count: 257)]
        try await expectInvalid("overlong runner arg", [longArg])
        var badRate = dictionary
        badRate["sample_rate"] = 4_000
        try await expectInvalid("sample rate below range", [badRate])
        var badRateHigh = dictionary
        badRateHigh["sample_rate"] = 200_000
        try await expectInvalid("sample rate above range", [badRateHigh])
        var badProtocol = dictionary
        badProtocol["protocol"] = "srt"
        try await expectInvalid("unsupported protocol", [badProtocol])
        var argsWithoutRuntime = basePackDictionary(id: "args-only")
        argsWithoutRuntime["runner_args"] = ["--x"]
        try await expectInvalid("runner fields without runtime", [argsWithoutRuntime])

        try expect(SpeechModelPack.isValidRunnerPath("runner.sh"), "plain runner filename")
        try expect(SpeechModelPack.isValidRunnerPath("bin/model-runner_v1"), "nested runner path")
        try expect(!SpeechModelPack.isValidRunnerPath(""), "empty runner path")
        try expect(!SpeechModelPack.isValidRunnerPath("../../runner"), "traversal path")
        try expect(!SpeechModelPack.isValidRunnerPath("with space"), "space path")
        try expect(!SpeechModelPack.isValidRunnerPath("a\\b"), "backslash path")
    }

    // MARK: - Pre-roll and PCM helpers

    @MainActor
    private static func checkPreRoll() async throws {
        var preRoll = AudioPreRollBuffer(maxSamples: 4)
        preRoll.append([1, 2, 3])
        try expectEqual(preRoll.count, 3, "short buffer keeps all samples")
        preRoll.append([4, 5])
        try expectEqual(preRoll.count, 4, "buffer stays bounded")
        try expectEqual(preRoll.drain(), [2, 3, 4, 5], "oldest samples are dropped first")
        try expectEqual(preRoll.count, 0, "drain clears the buffer")
        try expect(preRoll.drain().isEmpty, "second drain is empty")
        preRoll.append([9, 9])
        preRoll.reset()
        try expectEqual(preRoll.count, 0, "reset clears the buffer")

        var zero = AudioPreRollBuffer(maxSamples: 0)
        zero.append([1, 2, 3])
        try expectEqual(zero.count, 0, "zero capacity stores nothing")

        let pcm = SpeechAudio.pcm16Data([0, 1, -1])
        try expectEqual(pcm.count, 6, "three samples are six bytes")
        let bytes = Array(pcm)
        try expectEqual(bytes[0], 0, "zero sample low byte")
        try expectEqual(bytes[1], 0, "zero sample high byte")
        try expectEqual(Int16(bitPattern: UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)), 32767, "full scale little-endian")
        try expectEqual(Int16(bitPattern: UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)), -32767, "negative full scale little-endian")
    }

    // MARK: - Local pack backend

    @MainActor
    private static func checkLocalPackSuccessAndPreRoll() async throws {
        let fixture = try makeFixturePack(id: "pack-bytes", script: byteCountScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let backend = LocalPackSpeechBackend(
            pack: fixture.pack,
            packDirectory: fixture.base,
            configuration: .init(finishTimeoutSeconds: 3, startupTimeoutSeconds: 3)
        )
        var partials: [String] = []
        var finals: [String] = []
        var errors: [String] = []
        try backend.start(
            locale: "en-US",
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )
        // 500 ms of silence followed by 50 ms of loud audio. The 300 ms
        // pre-roll keeps 4800 samples before the loud chunk; the 4800-sample
        // buffer holds 4000 silence samples plus the 800 voiced samples.
        backend.append(samples: [Float](repeating: 0, count: 8_000), sampleRate: 16_000)
        backend.append(samples: sine(frequency: 440, amplitude: 0.2, count: 800), sampleRate: 16_000)
        backend.finish()

        let settled = await waitUntil(3) { !finals.isEmpty || !errors.isEmpty }
        try expect(settled, "runner produced a terminal event")
        try expectEqual(errors, [], "no runner errors")
        try expectEqual(partials, ["heard 9600"], "pre-roll bounded to 300 ms and streamed as PCM16")
        try expectEqual(finals, ["heard 9600"], "final text delivered once")
        backend.cancel()
        try expectEqual(finals.count, 1, "cancel after final emits nothing")
    }

    @MainActor
    private static func checkLocalPackResample() async throws {
        let fixture = try makeFixturePack(id: "pack-resample", script: byteCountScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let backend = LocalPackSpeechBackend(
            pack: fixture.pack,
            packDirectory: fixture.base,
            configuration: .init(finishTimeoutSeconds: 3, startupTimeoutSeconds: 3)
        )
        var finals: [String] = []
        var errors: [String] = []
        try backend.start(
            locale: "en-US",
            onPartial: { _ in },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )
        // 1600 samples at 48 kHz resample to 533 samples at 16 kHz = 1066 bytes.
        backend.append(samples: sine(frequency: 440, amplitude: 0.2, count: 1_600), sampleRate: 48_000)
        backend.finish()
        let settled = await waitUntil(3) { !finals.isEmpty || !errors.isEmpty }
        try expect(settled, "resampled runner settled")
        try expectEqual(errors, [], "no runner errors")
        try expectEqual(finals, ["heard 1066"], "audio resampled off the main actor before PCM16 streaming")
    }

    @MainActor
    private static func checkLocalPackErrors() async throws {
        // Runner error line is sanitized to a stable code.
        let errorFixture = try makeFixturePack(
            id: "pack-error",
            script: "#!/bin/sh\nprintf '{\"type\":\"error\",\"code\":\"boom!\"}\\n'\n"
        )
        defer { try? FileManager.default.removeItem(at: errorFixture.base) }
        let errorBackend = LocalPackSpeechBackend(
            pack: errorFixture.pack,
            packDirectory: errorFixture.base,
            configuration: .init(finishTimeoutSeconds: 1, startupTimeoutSeconds: 1)
        )
        var errorCodes: [String] = []
        try errorBackend.start(locale: "en-US", onPartial: { _ in }, onFinal: { _ in }, onError: { errorCodes.append($0) })
        let errorSettled = await waitUntil(2) { !errorCodes.isEmpty }
        try expect(errorSettled, "error line produced a callback")
        try expectEqual(errorCodes, ["boom"], "error code sanitized")

        // Malformed output reports invalid_output.
        let badFixture = try makeFixturePack(id: "pack-bad", script: "#!/bin/sh\nprintf 'not json\\n'\n")
        defer { try? FileManager.default.removeItem(at: badFixture.base) }
        let badBackend = LocalPackSpeechBackend(
            pack: badFixture.pack,
            packDirectory: badFixture.base,
            configuration: .init(finishTimeoutSeconds: 1, startupTimeoutSeconds: 1)
        )
        var badErrors: [String] = []
        try badBackend.start(locale: "en-US", onPartial: { _ in }, onFinal: { _ in }, onError: { badErrors.append($0) })
        let badSettled = await waitUntil(2) { !badErrors.isEmpty }
        try expect(badSettled, "malformed output produced a callback")
        try expectEqual(badErrors, ["invalid_output"], "malformed runner output is rejected")

        // Missing runner fails start without launching anything.
        let missingFixture = try makeFixturePack(id: "pack-missing", script: nil)
        defer { try? FileManager.default.removeItem(at: missingFixture.base) }
        let missingBackend = LocalPackSpeechBackend(pack: missingFixture.pack, packDirectory: missingFixture.base)
        do {
            try missingBackend.start(locale: "en-US", onPartial: { _ in }, onFinal: { _ in }, onError: { _ in })
            throw CheckFailure("missing runner must not start")
        } catch let error as SpeechBackendError {
            try expectEqual(error.code, "pack_runtime_missing", "missing runner code")
        }

        // Non-executable runner fails start.
        let notExecFixture = try makeFixturePack(id: "pack-noexec", script: "#!/bin/sh\nexit 0\n", executable: false)
        defer { try? FileManager.default.removeItem(at: notExecFixture.base) }
        let notExecBackend = LocalPackSpeechBackend(pack: notExecFixture.pack, packDirectory: notExecFixture.base)
        do {
            try notExecBackend.start(locale: "en-US", onPartial: { _ in }, onFinal: { _ in }, onError: { _ in })
            throw CheckFailure("non-executable runner must not start")
        } catch let error as SpeechBackendError {
            try expectEqual(error.code, "pack_runtime_not_executable", "non-executable runner code")
        }
    }

    @MainActor
    private static func checkLocalPackTimeoutAndCancel() async throws {
        let fixture = try makeFixturePack(
            id: "pack-timeout",
            script: "#!/bin/sh\ncat >/dev/null\nexec sleep 5\n"
        )
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let backend = LocalPackSpeechBackend(
            pack: fixture.pack,
            packDirectory: fixture.base,
            configuration: .init(finishTimeoutSeconds: 0.15, startupTimeoutSeconds: 2)
        )
        var finals: [String] = []
        var errors: [String] = []
        try backend.start(locale: "en-US", onPartial: { _ in }, onFinal: { finals.append($0) }, onError: { errors.append($0) })
        backend.finish()
        let settled = await waitUntil(2) { !errors.isEmpty || !finals.isEmpty }
        try expect(settled, "timeout produced a terminal callback")
        try expectEqual(finals, [], "no final on timeout")
        try expectEqual(errors, ["final_timeout"], "finish timeout reports final_timeout")

        // Cancel suppresses callbacks and stops the runner.
        let cancelFixture = try makeFixturePack(
            id: "pack-cancel",
            script: "#!/bin/sh\ncat >/dev/null\nexec sleep 5\n"
        )
        defer { try? FileManager.default.removeItem(at: cancelFixture.base) }
        let cancelBackend = LocalPackSpeechBackend(
            pack: cancelFixture.pack,
            packDirectory: cancelFixture.base,
            configuration: .init(finishTimeoutSeconds: 0.2, startupTimeoutSeconds: 2)
        )
        var cancelEvents = 0
        try cancelBackend.start(
            locale: "en-US",
            onPartial: { _ in cancelEvents += 1 },
            onFinal: { _ in cancelEvents += 1 },
            onError: { _ in cancelEvents += 1 }
        )
        cancelBackend.append(samples: sine(frequency: 440, amplitude: 0.2, count: 800), sampleRate: 16_000)
        cancelBackend.cancel()
        try await Task.sleep(for: .milliseconds(400))
        try expectEqual(cancelEvents, 0, "cancel emits no callbacks")
    }

    @MainActor
    private static func checkCorruptPackNeverActivates() async throws {
        let fixture = try makeFixturePack(id: "pack-corrupt", script: nil)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let issue = try require(SpeechPackRuntime.issue(pack: fixture.pack, in: fixture.base), "missing runner issue")
        try expectEqual(issue, .packRuntimeMissing, "missing runner reason")
        try expect(SpeechPackRuntime.runnerURL(for: fixture.pack, in: fixture.base) == nil, "missing runner has no URL")

        let notExecFixture = try makeFixturePack(id: "pack-noexec-2", script: "#!/bin/sh\nexit 0\n", executable: false)
        defer { try? FileManager.default.removeItem(at: notExecFixture.base) }
        try expectEqual(
            SpeechPackRuntime.issue(pack: notExecFixture.pack, in: notExecFixture.base),
            .packRuntimeNotExecutable,
            "non-executable issue"
        )

        let goodFixture = try makeFixturePack(id: "pack-proto", script: "#!/bin/sh\nexit 0\n")
        defer { try? FileManager.default.removeItem(at: goodFixture.base) }
        var unsupported = goodFixture.pack
        unsupported.wireProtocol = "srt"
        try expectEqual(
            SpeechPackRuntime.issue(pack: unsupported, in: goodFixture.base),
            .packUnsupportedProtocol,
            "unsupported protocol issue"
        )
        var escaping = goodFixture.pack
        escaping.runner = "../outside.sh"
        try expectEqual(
            SpeechPackRuntime.issue(pack: escaping, in: goodFixture.base),
            .packRuntimeMissing,
            "escaping runner is never resolved"
        )

        // Router refuses to select a corrupt pack.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mac-router-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let installer = SpeechModelInstaller(
            directory: directory,
            downloader: FakeModelDownloader(bytes: Data()),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        let router = SpeechBackendRouter(
            installer: installer,
            preference: .automatic,
            locale: "en-US",
            appleOnDeviceAvailable: false
        )
        // Install a valid legacy manifest (no runner) and confirm it is not loaded.
        let legacyPack = SpeechModelPack(
            id: "legacy-installed",
            name: "Legacy",
            version: "1",
            language: "en-US",
            approxBytes: 4,
            sha256: SpeechModelSha.sha256Hex(of: Data("data".utf8)),
            downloadURL: try testURL("legacy.bin")
        )
        let legacyInstaller = SpeechModelInstaller(
            directory: directory,
            downloader: FakeModelDownloader(bytes: Data("data".utf8)),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        _ = try await legacyInstaller.install(legacyPack) { _ in }
        let selection = router.select()
        try expect(selection.backend == nil, "legacy pack is not runnable")
        try expectEqual(selection.reason, .packRuntimeMissing, "install-only pack reports missing runtime")
        let status = router.status()
        try expectEqual(status.installedPackIDs, ["legacy-installed"], "installed is reported")
        try expectEqual(status.compatiblePackIDs, ["legacy-installed"], "compatible is reported separately")
        try expect(status.loadedBackend == nil, "nothing loaded")
        try expect(status.activeBackend == nil, "nothing active")
    }

    // MARK: - Router

    @MainActor
    private static func checkRouter() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mac-router-ok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = Data("speech-pack-bytes".utf8)
        let pack = try makeRunnablePack(id: "voice-en", payload: payload, runner: "runner.sh")
        let installer = SpeechModelInstaller(
            directory: directory,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        _ = try await installer.install(pack) { _ in }
        let runnerURL = directory.appendingPathComponent("voice-en").appendingPathComponent("runner.sh")
        try writeExecutable(runnerURL, content: byteCountScript)
        let runnerData = try Data(contentsOf: runnerURL)
        try expect(!runnerData.isEmpty, "runner script written")

        let router = SpeechBackendRouter(installer: installer, preference: .automatic, locale: "en-US", appleOnDeviceAvailable: true)
        let apple = router.select()
        try expectEqual(apple.backend, .appleOnDevice, "automatic prefers Apple when available")
        try expect(apple.pack == nil && apple.reason == nil, "Apple selection carries no pack or reason")
        try expectEqual(router.status().loadedBackend, .appleOnDevice, "loaded backend recorded")
        try expect(router.status().activeBackend == nil, "active stays separate until started")
        router.markActive(.appleOnDevice)
        try expectEqual(router.status().activeBackend, .appleOnDevice, "active backend recorded")

        router.appleOnDeviceAvailable = false
        let packSelection = router.select()
        try expectEqual(packSelection.backend, .modelPack, "automatic falls back to a compatible pack")
        try expectEqual(packSelection.pack?.id, "voice-en", "pack selected")
        try expectEqual(router.status().loadedBackend, .modelPack, "loaded backend is the pack")
        router.markActive(.modelPack)
        try expectEqual(router.status().activeBackend, .modelPack, "active pack recorded")
        try expectEqual(router.status().installedPackIDs, ["voice-en"], "installed list")
        try expectEqual(router.status().compatiblePackIDs, ["voice-en"], "compatible list")

        // Explicit Apple never switches to the pack.
        router.preference = .appleOnDevice
        let explicitApple = router.select()
        try expect(explicitApple.backend == nil, "explicit Apple does not switch to a pack")
        try expectEqual(explicitApple.reason, .appleOnDeviceUnavailable, "Apple unavailable reason")

        // Explicit pack works even when Apple is available.
        router.preference = .modelPack
        router.appleOnDeviceAvailable = true
        let explicitPack = router.select()
        try expectEqual(explicitPack.backend, .modelPack, "explicit pack selected even with Apple available")

        // Wrong locale reports no compatible pack.
        router.preference = .automatic
        router.appleOnDeviceAvailable = false
        router.locale = "de-DE"
        let wrongLocale = router.select()
        try expect(wrongLocale.backend == nil, "incompatible locale has no backend")
        try expectEqual(wrongLocale.reason, .noCompatiblePack, "no compatible pack reason")
        router.locale = "en-US"

        // Non-executable runner is reported, never loaded.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: runnerURL.path)
        let notExec = router.select()
        try expect(notExec.backend == nil, "non-executable pack is not loaded")
        try expectEqual(notExec.reason, .packRuntimeNotExecutable, "non-executable reason")
        try writeExecutable(runnerURL, content: byteCountScript)
        try expectEqual(router.select().backend, .modelPack, "executable runner works again")

        // Removal during a session: pack disappears, Apple is available.
        try installer.uninstall(id: "voice-en")
        router.appleOnDeviceAvailable = true
        router.preference = .automatic
        let afterRemoval = router.select()
        try expectEqual(afterRemoval.backend, .appleOnDevice, "removal returns to Apple on-device")
        router.markActive(.appleOnDevice)
        router.noteReason(.packRuntimeMissing)
        let status = router.status()
        try expectEqual(status.activeBackend, .appleOnDevice, "active backend follows removal")
        try expect(status.installedPackIDs.isEmpty, "removed pack no longer installed")
        try expectEqual(status.reason, .packRuntimeMissing, "removal reason stays visible")

        // Removal with Apple unavailable reports unavailable with a reason.
        router.appleOnDeviceAvailable = false
        let unavailable = router.select()
        try expect(unavailable.backend == nil, "nothing available after removal")
        try expectEqual(unavailable.reason, .appleOnDeviceUnavailable, "unavailable reason")
    }

    // MARK: - Fixtures

    private static let byteCountScript = """
    #!/bin/sh
    bytes=$(wc -c | tr -d ' ')
    printf '{"type":"partial","text":"heard %s"}\\n' "$bytes"
    printf '{"type":"final","text":"heard %s"}\\n' "$bytes"
    """

    private struct Fixture {
        let pack: SpeechModelPack
        let base: URL
    }

    @MainActor
    private static func makeFixturePack(
        id: String,
        script: String?,
        executable: Bool = true,
        sampleRate: Int = 16_000
    ) throws -> Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mac-speech-pack-\(UUID().uuidString)", isDirectory: true)
        let packDirectory = base.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: packDirectory, withIntermediateDirectories: true)
        try Data("model".utf8).write(to: packDirectory.appendingPathComponent("model.bin"))
        if let script {
            let runnerURL = packDirectory.appendingPathComponent("runner.sh")
            try Data(script.utf8).write(to: runnerURL)
            if executable {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runnerURL.path)
            }
        }
        let pack = SpeechModelPack(
            id: id,
            name: "Fixture Pack",
            version: "1.0.0",
            language: "en-US",
            approxBytes: 5,
            sha256: String(repeating: "a", count: 64),
            downloadURL: try testURL("\(id).bin"),
            license: "MIT",
            runtime: "command",
            runner: "runner.sh",
            runnerArgs: nil,
            sampleRate: sampleRate,
            wireProtocol: "jsonl"
        )
        return Fixture(pack: pack, base: base)
    }

    private static func makeRunnablePack(id: String, payload: Data, runner: String) throws -> SpeechModelPack {
        SpeechModelPack(
            id: id,
            name: "Runnable Pack",
            version: "1.0.0",
            language: "en-US",
            approxBytes: Int64(payload.count),
            sha256: SpeechModelSha.sha256Hex(of: payload),
            downloadURL: try testURL("\(id).bin"),
            license: "MIT",
            runtime: "command",
            runner: runner,
            runnerArgs: [],
            sampleRate: 16_000,
            wireProtocol: "jsonl"
        )
    }

    private static func writeExecutable(_ url: URL, content: String) throws {
        try Data(content.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private static func sine(frequency: Double, amplitude: Float, count: Int) -> [Float] {
        var samples = [Float](repeating: 0, count: count)
        let twoPi = 2 * Double.pi
        for index in 0..<count {
            samples[index] = amplitude * Float(sin(twoPi * frequency * Double(index) / 16_000))
        }
        return samples
    }

    private static func basePackDictionary(id: String) -> [String: Any] {
        [
            "id": id,
            "name": "Fixture",
            "version": "1.0.0",
            "language": "en-US",
            "approxBytes": 2048,
            "sha256": String(repeating: "a", count: 64),
            "downloadURL": "https://models.example.invalid/\(id).bin",
        ]
    }

    private static func manifestData(_ packs: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "models": packs], options: [])
    }

    @MainActor
    private static func expectInvalid(_ label: String, _ packs: [[String: Any]]) async throws {
        do {
            _ = try SpeechModelManifestLoader.parse(try manifestData(packs))
            throw CheckFailure("\(label): expected invalidPack")
        } catch let error as SpeechModelError {
            try expectEqual(error, .invalidPack, label)
        }
    }

    private static func testURL(_ name: String) throws -> URL {
        guard let url = URL(string: "https://models.example.invalid/\(name)") else {
            throw CheckFailure("could not build test URL")
        }
        return url
    }

    @MainActor
    private static func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }
}
