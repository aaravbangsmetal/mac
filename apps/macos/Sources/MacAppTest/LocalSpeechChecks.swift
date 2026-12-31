import Foundation
import MacKit
import Speech

enum LocalSpeechChecks {
    @MainActor
    static func register() {
        check("speech.audio") { try await checkAudio() }
        check("speech.chunker") { try await checkChunker() }
        check("speech.manifest") { try await checkManifest() }
        check("speech.manifest.rules") { try await checkManifestRules() }
        check("speech.sha256") { try await checkSHA256() }
        check("speech.installer.success") { try await checkInstallerSuccess() }
        check("speech.installer.failures") { try await checkInstallerFailures() }
        check("speech.installer.pathSafety") { try await checkInstallerPathSafety() }
        check("speech.policy") { try await checkPolicy() }
        check("speech.authorization") { try await checkAuthorization() }
        check("speech.coordinator") { try await checkCoordinator() }
    }

    // MARK: - Audio

    @MainActor
    private static func checkAudio() async throws {
        let empty = SpeechAudio.resample([], from: 48000, to: 16000)
        try expect(empty.isEmpty, "empty resample is empty")

        let identity = SpeechAudio.resample([0.25, -0.5, 0.75], from: 16000, to: 16000)
        try expectEqual(identity, [0.25, -0.5, 0.75], "same-rate resample is identity")

        let down = SpeechAudio.resample([1, 2, 3, 4, 5, 6], from: 48000, to: 16000)
        try expectEqual(down.count, 2, "48k to 16k output length")
        try expectEqual(down[0], 1, "48k to 16k first sample")
        try expectEqual(down[1], 4, "48k to 16k second sample")

        let up = SpeechAudio.resample([0, 1], from: 8000, to: 16000)
        try expectEqual(up.count, 4, "8k to 16k output length")
        try expect(abs(up[0] - 0) < 0.0001, "upsample sample 0")
        try expect(abs(up[1] - 0.5) < 0.0001, "upsample interpolates midpoint")
        try expect(abs(up[2] - 1) < 0.0001, "upsample sample 2")
        try expect(abs(up[3] - 1) < 0.0001, "upsample clamps past the end")

        let defaultTarget = SpeechAudio.resample(Array(repeating: Float(0.5), count: 480), from: 48000)
        try expectEqual(defaultTarget.count, 160, "default target rate is 16 kHz")
        try expect(defaultTarget.allSatisfy { abs($0 - 0.5) < 0.0001 }, "constant input stays constant")

        try expect(SpeechAudio.resample([1, 2, 3], from: 0, to: 16000).isEmpty, "invalid source rate yields empty")
        try expect(SpeechAudio.resample([1, 2, 3], from: 48000, to: -1).isEmpty, "invalid target rate yields empty")

        try expect(abs(SpeechAudio.rms([0.5, -0.5]) - 0.5) < 0.0001, "rms of +/-0.5 is 0.5")
        try expectEqual(SpeechAudio.rms([]), 0, "rms of empty is 0")

        let ints = SpeechAudio.toInt16([0, 1, -1, 2, -2, 0.5])
        try expectEqual(ints, [0, 32767, -32767, 32767, -32767, 16384], "toInt16 clamps and rounds")

        // WAV header
        let samples: [Float] = [0, 0.5, -0.5, 1, -1]
        let wav = SpeechAudio.wavData(samples: samples, sampleRate: 16000)
        let bytes = Array(wav)
        try expectEqual(bytes.count, 44 + samples.count * 2, "wav total size")
        try expectEqual(ascii(bytes, 0..<4), "RIFF", "RIFF tag")
        try expectEqual(leUInt32(bytes, 4), UInt32(36 + samples.count * 2), "RIFF size")
        try expectEqual(ascii(bytes, 8..<12), "WAVE", "WAVE tag")
        try expectEqual(ascii(bytes, 12..<16), "fmt ", "fmt tag")
        try expectEqual(leUInt32(bytes, 16), 16, "fmt chunk size")
        try expectEqual(leUInt16(bytes, 20), 1, "PCM format")
        try expectEqual(leUInt16(bytes, 22), 1, "mono channel count")
        try expectEqual(leUInt32(bytes, 24), 16000, "sample rate")
        try expectEqual(leUInt32(bytes, 28), 32000, "byte rate")
        try expectEqual(leUInt16(bytes, 32), 2, "block align")
        try expectEqual(leUInt16(bytes, 34), 16, "bits per sample")
        try expectEqual(ascii(bytes, 36..<40), "data", "data tag")
        try expectEqual(leUInt32(bytes, 40), UInt32(samples.count * 2), "data chunk size")
        try expectEqual(Int16(bitPattern: leUInt16(bytes, 44)), 0, "first PCM sample")
        try expectEqual(Int16(bitPattern: leUInt16(bytes, 46)), Int16((0.5 * 32767.0).rounded()), "second PCM sample little-endian")

        let emptyWav = Array(SpeechAudio.wavData(samples: [], sampleRate: 44100))
        try expectEqual(emptyWav.count, 44, "empty wav header only")
        try expectEqual(leUInt32(emptyWav, 4), 36, "empty wav RIFF size")
        try expectEqual(leUInt32(emptyWav, 24), 44100, "empty wav keeps sample rate")
    }

    @MainActor
    private static func checkChunker() async throws {
        var chunker = AudioChunker()
        try expectEqual(chunker.frameSamples, 320, "default frame is 320 samples")
        try expect(abs(chunker.frameDuration - 0.02) < 0.000001, "default frame is 20 ms")

        let none = chunker.append(Array(repeating: Float(0.1), count: 100))
        try expect(none.isEmpty, "no frame before 320 samples")

        let first = chunker.append(Array(repeating: Float(0.2), count: 250))
        try expectEqual(first.count, 1, "350 samples emit one frame")
        try expectEqual(first.first?.count, 320, "frame size is 320")
        try expectEqual(first.first?.first, 0.1, "frame starts with buffered tail")
        try expectEqual(first.first?[99], 0.1, "buffered tail boundary")
        try expectEqual(first.first?[100], 0.2, "new samples follow the tail")
        try expectEqual(chunker.pendingSampleCount, 30, "30 samples remain")

        let second = chunker.append(Array(repeating: Float(0.3), count: 300))
        try expectEqual(second.count, 1, "330 buffered samples emit one frame")
        try expectEqual(second.first?[29], 0.2, "old remainder at end of frame")
        try expectEqual(second.first?[30], 0.3, "new samples after remainder")
        try expectEqual(chunker.pendingSampleCount, 10, "10 samples remain")

        let tail = chunker.flush()
        try expectEqual(tail.count, 10, "flush returns partial frame")
        try expectEqual(tail.first, 0.3, "flush preserves samples")
        try expect(chunker.flush().isEmpty, "second flush is empty")
        try expectEqual(chunker.pendingSampleCount, 0, "flush clears buffer")

        let exact = chunker.append(Array(repeating: Float(0.25), count: 640))
        try expectEqual(exact.count, 2, "exact multiple emits two frames")
        try expect(exact.allSatisfy { $0.count == 320 }, "both frames are full")
        try expect(chunker.pendingSampleCount == 0, "no remainder after exact multiple")

        let tiny = chunker.append([0.5, 0.5, 0.5])
        try expect(tiny.isEmpty, "three samples emit nothing")
        let tinyTail = chunker.flush()
        try expectEqual(tinyTail, [0.5, 0.5, 0.5], "tiny tail is returned intact")
    }

    // MARK: - Manifest

    @MainActor
    private static func checkManifest() async throws {
        let first = packDictionary(
            id: "voice-small-en",
            name: "Voice Small English",
            version: "1.0.0",
            language: "en-US",
            approxBytes: 2048,
            sha256: String(repeating: "a", count: 64),
            downloadURL: "https://models.example.invalid/packs/voice-small-en.bin",
            license: "MIT"
        )
        var second = packDictionary(
            id: "voice-multi",
            name: "Voice Multi",
            version: "2.1.0",
            approxBytes: 4096,
            sha256: String(repeating: "B", count: 64),
            downloadURL: "https://models.example.invalid/packs/voice-multi.bin"
        )
        second.removeValue(forKey: "language")
        second.removeValue(forKey: "license")

        let validData = try manifestData(packDictionaries: [first, second])
        let manifest = try SpeechModelManifestLoader.parse(validData)
        try expectEqual(manifest.schemaVersion, 1, "schema version parsed")
        try expectEqual(manifest.models.count, 2, "two models parsed")
        try expectEqual(manifest.models[0].id, "voice-small-en", "id preserved")
        try expectEqual(manifest.models[0].name, "Voice Small English", "name preserved")
        try expectEqual(manifest.models[0].version, "1.0.0", "version preserved")
        try expectEqual(manifest.models[0].language, "en-US", "language preserved")
        try expectEqual(manifest.models[0].approxBytes, 2048, "approxBytes preserved")
        try expectEqual(manifest.models[0].sha256, String(repeating: "a", count: 64), "sha256 preserved")
        try expectEqual(manifest.models[0].downloadURL.absoluteString, "https://models.example.invalid/packs/voice-small-en.bin", "URL preserved")
        try expectEqual(manifest.models[0].license, "MIT", "license preserved")
        try expect(manifest.models[1].language == nil, "missing language decodes as nil")
        try expect(manifest.models[1].license == nil, "missing license decodes as nil")
        try expectEqual(manifest.models[1].normalizedSHA256, String(repeating: "b", count: 64), "normalized digest lowercases")

        // Exactly 8 GiB is allowed; one byte more is not.
        let boundary = try SpeechModelManifestLoader.parse(try manifestData(packDictionaries: [
            packDictionary(approxBytes: SpeechModelPack.maxApproxBytes),
        ]))
        try expectEqual(boundary.models.first?.approxBytes, 8 * 1024 * 1024 * 1024, "8 GiB accepted")
        try await expectInvalidManifest("over 8 GiB", try manifestData(packDictionaries: [
            packDictionary(approxBytes: SpeechModelPack.maxApproxBytes + 1),
        ]))
        try await expectInvalidManifest("negative bytes", try manifestData(packDictionaries: [
            packDictionary(approxBytes: -1),
        ]))

        // Schema and container rules
        try await expectInvalidManifest("schema 2", try manifestData(schemaVersion: 2, packDictionaries: [first]))
        try await expectInvalidManifest("schema 0", try manifestData(schemaVersion: 0, packDictionaries: [first]))
        try await expectInvalidManifest("malformed JSON", Data("{ not json".utf8))
        try await expectInvalidManifest("empty data", Data())
        try await expectInvalidManifest("wrong top-level type", Data("[]".utf8))
    }

    @MainActor
    private static func checkManifestRules() async throws {
        let template = packDictionary()

        // An empty model list is structurally valid.
        let empty = try SpeechModelManifestLoader.parse(try manifestData(packDictionaries: []))
        try expect(empty.models.isEmpty, "empty manifest parses with zero models")

        // Duplicate ids, including case-only duplicates, are rejected.
        try await expectInvalidManifest("duplicate id", try manifestData(packDictionaries: [
            packDictionary(id: "voice-a"),
            packDictionary(id: "voice-a"),
        ]))
        try await expectInvalidManifest("case-insensitive duplicate id", try manifestData(packDictionaries: [
            packDictionary(id: "Voice-A"),
            packDictionary(id: "voice-a"),
        ]))

        // Bad ids
        for badID in ["../escape", "a/b", "..", ".", "", "has space", "dot.name", "back\\slash", "päck", String(repeating: "a", count: 65)] {
            try await expectInvalidManifest("bad id '\(badID)'", try manifestData(packDictionaries: [
                packDictionary(id: badID),
            ]))
        }
        try expect((try? SpeechModelManifestLoader.parse(try manifestData(packDictionaries: [
            packDictionary(id: "ok-id_09"),
        ]))) != nil, "letters digits dash underscore id accepted")

        // Bad sha256
        for badHash in ["", "abc", String(repeating: "a", count: 63), String(repeating: "a", count: 65), String(repeating: "g", count: 64), String(repeating: "a", count: 63) + " "] {
            try await expectInvalidManifest("bad sha", try manifestData(packDictionaries: [
                packDictionary(sha256: badHash),
            ]))
        }

        // URL rules: HTTPS only, host required.
        for badURL in [
            "http://models.example.invalid/pack.bin",
            "http://127.0.0.1/pack.bin",
            "file:///tmp/pack.bin",
            "ftp://models.example.invalid/pack.bin",
            "https:///missing-host",
            "not a url",
        ] {
            try await expectInvalidManifest("bad url \(badURL)", try manifestData(packDictionaries: [
                packDictionary(downloadURL: badURL),
            ]))
        }

        // Empty name or version
        try await expectInvalidManifest("empty name", try manifestData(packDictionaries: [
            packDictionary(name: "   "),
        ]))
        try await expectInvalidManifest("empty version", try manifestData(packDictionaries: [
            packDictionary(version: ""),
        ]))

        // Model cap is 50; 51 is rejected.
        let fifty = (0..<50).map { packDictionary(id: "voice-\($0)") }
        let atCap = try SpeechModelManifestLoader.parse(try manifestData(packDictionaries: fifty))
        try expectEqual(atCap.models.count, 50, "50 models accepted")
        let fiftyOne = (0..<51).map { packDictionary(id: "voice-\($0)") }
        try await expectInvalidManifest("51 models rejected", try manifestData(packDictionaries: fiftyOne))

        // Extra JSON keys are ignored by Codable.
        var extra = template
        extra["unknownField"] = "ignored"
        let withExtra = try SpeechModelManifestLoader.parse(try manifestData(packDictionaries: [extra]))
        try expectEqual(withExtra.models.count, 1, "unknown fields are ignored")

        // Local file loading works and validates the same way.
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("manifest.json")
        let goodData = try manifestData(packDictionaries: [template])
        try goodData.write(to: fileURL)
        let loaded = try await SpeechModelManifestLoader.load(from: fileURL)
        try expectEqual(loaded, try SpeechModelManifestLoader.parse(goodData), "file loader matches parse")
        try expectEqual(loaded.models.first?.id, "pack-one", "file loader reads first pack")

        let missingFile = root.appendingPathComponent("missing.json")
        try await expectSpeechError(.invalidPack, "missing manifest file") {
            _ = try await SpeechModelManifestLoader.load(from: missingFile)
        }

        // Remote manifests must be HTTPS; HTTP is rejected before any request.
        let remoteHTTP = URL(string: "http://models.example.invalid/manifest.json") ?? fileURL
        try await expectSpeechError(.invalidPack, "http manifest URL rejected") {
            _ = try await SpeechModelManifestLoader.load(from: remoteHTTP)
        }
    }

    // MARK: - SHA-256

    @MainActor
    private static func checkSHA256() async throws {
        let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let abcHash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

        try expectEqual(SpeechModelSha.sha256Hex(of: Data()), emptyHash, "sha256 of empty data")
        try expectEqual(SpeechModelSha.sha256Hex(of: Data("abc".utf8)), abcHash, "sha256 of abc")

        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let emptyFile = root.appendingPathComponent("empty.bin")
        try Data().write(to: emptyFile)
        try expectEqual(try SpeechModelSha.sha256Hex(ofFileAt: emptyFile), emptyHash, "sha256 of empty file")

        let abcFile = root.appendingPathComponent("abc.bin")
        try Data("abc".utf8).write(to: abcFile)
        try expectEqual(try SpeechModelSha.sha256Hex(ofFileAt: abcFile), abcHash, "sha256 of abc file")

        // Larger than the streaming chunk size so multiple reads are exercised.
        var large = Data(count: 3 * 1024 * 1024 + 17)
        for index in 0..<large.count {
            large[index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7)
        }
        let largeFile = root.appendingPathComponent("large.bin")
        try large.write(to: largeFile)
        try expectEqual(
            try SpeechModelSha.sha256Hex(ofFileAt: largeFile),
            SpeechModelSha.sha256Hex(of: large),
            "streaming hash matches in-memory hash"
        )

        try await expectSpeechError(.ioFailed, "missing file hash") {
            _ = try SpeechModelSha.sha256Hex(ofFileAt: root.appendingPathComponent("missing.bin"))
        }
    }

    // MARK: - Installer

    @MainActor
    private static func checkInstallerSuccess() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("SpeechModels", isDirectory: true)

        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) })
        let pack = try makePack(id: "voice-small-en", name: "Voice Small English", language: "en-US", bytes: payload)
        let downloader = FakeModelDownloader(bytes: payload)
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let installer = SpeechModelInstaller(
            directory: base,
            downloader: downloader,
            freeSpaceProvider: { _ in 1_000_000_000 },
            clock: { fixedDate }
        )

        try expect(installer.installed().isEmpty, "fresh installer lists nothing")
        try expect(!installer.isInstalled(id: pack.id), "fresh installer is not installed")
        try expect(!installer.verifyInstalled(id: pack.id), "fresh installer verify is false")
        try expectEqual(installer.totalBytesOnDisk(), 0, "fresh installer uses no disk")

        let recorder = ProgressRecorder()
        let directory = try await installer.install(pack) { recorder.append($0) }
        try expectEqual(directory, base.appendingPathComponent(pack.id, isDirectory: true), "install returns pack directory")

        let fileManager = FileManager.default
        let packURL = directory.appendingPathComponent("pack.json")
        let modelURL = directory.appendingPathComponent("model.bin")
        let indexURL = base.appendingPathComponent("installed.json")
        try expect(fileManager.fileExists(atPath: packURL.path), "pack.json exists")
        try expect(fileManager.fileExists(atPath: modelURL.path), "model.bin exists")
        try expect(fileManager.fileExists(atPath: indexURL.path), "installed.json exists")
        try expectEqual(try Data(contentsOf: modelURL), payload, "model bytes installed verbatim")

        let storedPack = try JSONDecoder().decode(SpeechModelPack.self, from: Data(contentsOf: packURL))
        try expectEqual(storedPack, pack, "pack.json round-trips")

        try expect(installer.isInstalled(id: pack.id), "isInstalled after install")
        try expectEqual(installer.installed(), [pack], "installed() returns the pack")
        try expect(installer.verifyInstalled(id: pack.id), "verifyInstalled passes")
        let records = installer.installedRecords()
        try expectEqual(records.count, 1, "one installed record")
        try expectEqual(records.first?.installedAt, fixedDate, "clock supplies installedAt")
        try expect(installer.totalBytesOnDisk() >= Int64(payload.count), "totalBytesOnDisk covers the payload")
        try expectEqual(downloader.downloadCount, 1, "exactly one download")
        try expectEqual(downloader.requestedURLs.first, pack.downloadURL, "downloader used manifest URL")

        let contents = try fileManager.contentsOfDirectory(atPath: base.path)
        try expect(contents.allSatisfy { !$0.hasPrefix(".install-") }, "temporary install directory removed")

        for _ in 0..<200 where recorder.values.last != 1.0 {
            await Task.yield()
        }
        try expect(recorder.values.contains(1.0), "progress reaches 1.0")
        try expect(recorder.values.allSatisfy { $0 >= 0 && $0 <= 1 }, "progress stays in 0...1")

        // Unknown and malformed ids never verify.
        try expect(!installer.verifyInstalled(id: "unknown-pack"), "unknown verify is false")
        try expect(!installer.verifyInstalled(id: "../escape"), "unsafe id verify is false")
        try expect(!installer.isInstalled(id: "../escape"), "unsafe id is not installed")

        // Installing the same id again is refused.
        try await expectSpeechError(.alreadyInstalled, "duplicate install") {
            _ = try await installer.install(pack) { _ in }
        }
        try expectEqual(downloader.downloadCount, 1, "duplicate install does not download again")

        // A second pack appends to installed.json.
        let secondPayload = Data("second pack bytes".utf8)
        let secondPack = try makePack(id: "voice-multi", name: "Voice Multi", language: nil, bytes: secondPayload, urlString: "https://models.example.invalid/packs/voice-multi.bin")
        let secondInstaller = SpeechModelInstaller(
            directory: base,
            downloader: FakeModelDownloader(bytes: secondPayload),
            freeSpaceProvider: { _ in 1_000_000_000 }
        )
        let secondDirectory = try await secondInstaller.install(secondPack) { _ in }
        try expect(secondInstaller.installed().map(\.id) == [pack.id, secondPack.id], "installed.json appends in order")
        try expect(secondInstaller.verifyInstalled(id: secondPack.id), "second pack verifies")
        try expectEqual(secondDirectory.lastPathComponent, secondPack.id, "second directory name")
        try expectEqual(secondInstaller.installedRecords().count, 2, "two installed records")

        // Tampering with model.bin fails verification.
        try Data("tampered".utf8).write(to: modelURL)
        try expect(!installer.verifyInstalled(id: pack.id), "tampered pack fails verify")
        // Another tampered pack.json fails verification too.
        let otherPackURL = secondDirectory.appendingPathComponent("pack.json")
        try Data("{}".utf8).write(to: otherPackURL)
        try expect(!installer.verifyInstalled(id: secondPack.id), "broken pack.json fails verify")

        // Uninstall removes directory and index entry.
        try installer.uninstall(id: pack.id)
        try expect(!installer.isInstalled(id: pack.id), "uninstall removes index entry")
        try expect(!fileManager.fileExists(atPath: directory.path), "uninstall removes directory")
        try expect(!installer.verifyInstalled(id: pack.id), "uninstalled pack does not verify")
        try expectEqual(installer.installed().map(\.id), [secondPack.id], "index keeps other packs")
        try await expectSpeechError(.notInstalled, "uninstall twice") {
            try installer.uninstall(id: pack.id)
        }
        try await expectSpeechError(.notInstalled, "uninstall unknown") {
            try installer.uninstall(id: "unknown-pack")
        }

        try installer.uninstall(id: secondPack.id)
        try expect(installer.installed().isEmpty, "all packs uninstalled")
        let remaining = try fileManager.contentsOfDirectory(atPath: base.path)
        try expectEqual(remaining, ["installed.json"], "only the empty index remains")
        try expectEqual(installer.totalBytesOnDisk(), Int64((try Data(contentsOf: indexURL)).count), "disk usage is just the index")

        // The free-space helper matches approxBytes * 1.2 rounded up.
        try expectEqual(SpeechModelInstaller.requiredFreeBytes(for: 1000), 1200, "1000 bytes needs 1200")
        try expectEqual(SpeechModelInstaller.requiredFreeBytes(for: 2048), 2458, "2048 bytes needs 2458")
        try expectEqual(SpeechModelInstaller.requiredFreeBytes(for: 0), 0, "zero bytes needs zero")
        try expect(SpeechModelInstaller.defaultFreeSpace(at: base) >= 0, "default free space is non-negative")
    }

    @MainActor
    private static func checkInstallerFailures() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("some payload bytes".utf8)

        // Checksum mismatch leaves nothing behind.
        let mismatchBase = root.appendingPathComponent("Mismatch")
        let mismatchPack = SpeechModelPack(
            id: "bad-checksum",
            name: "Bad Checksum",
            version: "1.0.0",
            language: "en-US",
            approxBytes: Int64(payload.count),
            sha256: String(repeating: "0", count: 64),
            downloadURL: try testURL("bad-checksum.bin"),
            license: nil
        )
        let mismatchInstaller = SpeechModelInstaller(
            directory: mismatchBase,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        try await expectSpeechError(.checksumMismatch, "checksum mismatch") {
            _ = try await mismatchInstaller.install(mismatchPack) { _ in }
        }
        try expect(mismatchInstaller.installed().isEmpty, "no record after mismatch")
        try expect(!FileManager.default.fileExists(atPath: mismatchBase.appendingPathComponent(mismatchPack.id).path), "no pack directory after mismatch")
        let mismatchContents = try FileManager.default.contentsOfDirectory(atPath: mismatchBase.path)
        try expect(mismatchContents.isEmpty, "temp directory cleaned after mismatch: \(mismatchContents)")

        // Free space must be strictly greater than approxBytes * 1.2.
        let spaceBase = root.appendingPathComponent("Space")
        let spacePack = try makePack(id: "space-pack", bytes: payload, approxBytes: 1000)
        let exactDownloader = FakeModelDownloader(bytes: payload)
        let tightInstaller = SpeechModelInstaller(
            directory: spaceBase,
            downloader: exactDownloader,
            freeSpaceProvider: { _ in 1200 }
        )
        try await expectSpeechError(.insufficientSpace, "exact threshold is not enough") {
            _ = try await tightInstaller.install(spacePack) { _ in }
        }
        try expectEqual(exactDownloader.downloadCount, 0, "no download when space is short")
        try expect(!FileManager.default.fileExists(atPath: spaceBase.path), "base directory not created when space is short")
        let lowerInstaller = SpeechModelInstaller(
            directory: spaceBase,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1199 }
        )
        try await expectSpeechError(.insufficientSpace, "below threshold rejected") {
            _ = try await lowerInstaller.install(spacePack) { _ in }
        }
        let enoughInstaller = SpeechModelInstaller(
            directory: spaceBase,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1201 }
        )
        _ = try await enoughInstaller.install(spacePack) { _ in }
        try expect(enoughInstaller.verifyInstalled(id: spacePack.id), "one byte over threshold installs")

        // Downloader failure cleans up temp files.
        let failBase = root.appendingPathComponent("Fail")
        let failingDownloader = FakeModelDownloader(bytes: Data(), failure: .downloadFailed)
        let failingInstaller = SpeechModelInstaller(
            directory: failBase,
            downloader: failingDownloader,
            freeSpaceProvider: { _ in 1_000_000 }
        )
        try await expectSpeechError(.downloadFailed, "download failure") {
            _ = try await failingInstaller.install(try makePack(id: "fail-pack", bytes: payload)) { _ in }
        }
        try expectEqual(failingDownloader.downloadCount, 1, "attempted one download")
        try expect(failingInstaller.installed().isEmpty, "no record after download failure")
        let failContents = try FileManager.default.contentsOfDirectory(atPath: failBase.path)
        try expect(failContents.isEmpty, "temp directory cleaned after download failure: \(failContents)")

        // Downloader writing nothing is rejected.
        let emptyBase = root.appendingPathComponent("EmptyDownload")
        let emptyInstaller = SpeechModelInstaller(
            directory: emptyBase,
            downloader: FakeModelDownloader(bytes: Data()),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        try await expectSpeechError(.checksumMismatch, "empty download mismatches non-empty hash") {
            _ = try await emptyInstaller.install(try makePack(id: "empty-download", bytes: payload)) { _ in }
        }

        // Packs that bypassed the manifest loader are still validated by the installer.
        let guardBase = root.appendingPathComponent("Guards")
        let guardDownloader = FakeModelDownloader(bytes: payload)
        let guardInstaller = SpeechModelInstaller(
            directory: guardBase,
            downloader: guardDownloader,
            freeSpaceProvider: { _ in 1_000_000_000 }
        )
        let goodHash = SpeechModelSha.sha256Hex(of: payload)
        let badPacks: [(String, SpeechModelPack)] = [
            ("traversal id", SpeechModelPack(id: "../escape", name: "Bad", version: "1", language: "en", approxBytes: 10, sha256: goodHash, downloadURL: try testURL("x.bin"), license: nil)),
            ("slash id", SpeechModelPack(id: "a/b", name: "Bad", version: "1", language: "en", approxBytes: 10, sha256: goodHash, downloadURL: try testURL("x.bin"), license: nil)),
            ("http url", SpeechModelPack(id: "http-pack", name: "Bad", version: "1", language: "en", approxBytes: 10, sha256: goodHash, downloadURL: URL(fileURLWithPath: "/tmp/x.bin"), license: nil)),
            ("bad sha", SpeechModelPack(id: "bad-sha", name: "Bad", version: "1", language: "en", approxBytes: 10, sha256: "xyz", downloadURL: try testURL("x.bin"), license: nil)),
            ("negative bytes", SpeechModelPack(id: "negative", name: "Bad", version: "1", language: "en", approxBytes: -5, sha256: goodHash, downloadURL: try testURL("x.bin"), license: nil)),
            ("too large", SpeechModelPack(id: "huge", name: "Bad", version: "1", language: "en", approxBytes: SpeechModelPack.maxApproxBytes + 1, sha256: goodHash, downloadURL: try testURL("x.bin"), license: nil)),
            ("empty name", SpeechModelPack(id: "no-name", name: "", version: "1", language: "en", approxBytes: 10, sha256: goodHash, downloadURL: try testURL("x.bin"), license: nil)),
            ("empty version", SpeechModelPack(id: "no-version", name: "Bad", version: " ", language: "en", approxBytes: 10, sha256: goodHash, downloadURL: try testURL("x.bin"), license: nil)),
        ]
        for (label, pack) in badPacks {
            try await expectSpeechError(.invalidPack, "installer rejects \(label)") {
                _ = try await guardInstaller.install(pack) { _ in }
            }
        }
        try expectEqual(guardDownloader.downloadCount, 0, "invalid packs never download")
        try expect(guardInstaller.installed().isEmpty, "invalid packs are not recorded")
        try expect(!FileManager.default.fileExists(atPath: guardBase.path), "invalid packs do not create the base directory")
    }

    @MainActor
    private static func checkInstallerPathSafety() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("Nested", isDirectory: true).appendingPathComponent("SpeechModels", isDirectory: true)
        let payload = Data("safe payload".utf8)
        let downloader = FakeModelDownloader(bytes: payload)
        let installer = SpeechModelInstaller(
            directory: base,
            downloader: downloader,
            freeSpaceProvider: { _ in 1_000_000 }
        )
        let sentinel = root.appendingPathComponent("sentinel.txt")
        try Data("keep".utf8).write(to: sentinel)

        let unsafeIDs = ["../escape", "..", ".", "a/b", "/tmp/evil", "a\\b", "with space", "dot.name", "päck", String(repeating: "x", count: 65)]
        for unsafe in unsafeIDs {
            try expect(!SpeechModelPack.isValidIdentifier(unsafe), "identifier '\(unsafe)' rejected")
            let pack = SpeechModelPack(
                id: unsafe,
                name: "Unsafe",
                version: "1.0.0",
                language: "en-US",
                approxBytes: Int64(payload.count),
                sha256: SpeechModelSha.sha256Hex(of: payload),
                downloadURL: try testURL("unsafe.bin"),
                license: nil
            )
            try await expectSpeechError(.invalidPack, "unsafe id installed rejected: \(unsafe)") {
                _ = try await installer.install(pack) { _ in }
            }
            try await expectSpeechError(.invalidPack, "unsafe uninstall rejected: \(unsafe)") {
                try installer.uninstall(id: unsafe)
            }
        }
        try expectEqual(downloader.downloadCount, 0, "unsafe ids never reach the downloader")
        try expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("escape").path), "no file escaped the base directory")
        try expect(FileManager.default.fileExists(atPath: sentinel.path), "sentinel untouched")
        try expectEqual(try Data(contentsOf: sentinel), Data("keep".utf8), "sentinel content untouched")
        try expectEqual(SpeechModelPack.isValidIdentifier("safe-id_09"), true, "safe identifier accepted")
        try expectEqual(SpeechModelPack.isValidIdentifier(""), false, "empty identifier rejected")
        try expectEqual(SpeechModelPack.isValidIdentifier("a.b"), false, "dotted identifier rejected")
        try expectEqual(SpeechModelPack.isValidIdentifier(String(repeating: "a", count: 64)), true, "64 char identifier accepted")
        try expectEqual(SpeechModelPack.isValidIdentifier(String(repeating: "a", count: 65)), false, "65 char identifier rejected")

        // A pack directory that exists without an index entry blocks install.
        let orphanBase = root.appendingPathComponent("Orphan", isDirectory: true)
        let orphanPack = try makePack(id: "orphan-pack", bytes: payload)
        try FileManager.default.createDirectory(
            at: orphanBase.appendingPathComponent(orphanPack.id, isDirectory: true),
            withIntermediateDirectories: true
        )
        let orphanInstaller = SpeechModelInstaller(
            directory: orphanBase,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        try await expectSpeechError(.ioFailed, "existing orphan directory blocks install") {
            _ = try await orphanInstaller.install(orphanPack) { _ in }
        }
        try expect(orphanInstaller.installed().isEmpty, "orphan directory is not recorded")
    }

    // MARK: - Policy and authorization

    @MainActor
    private static func checkPolicy() async throws {
        let standard = SpeechEnginePolicy()
        try expectEqual(standard.preferred, .appleOnDevice, "default engine is Apple on-device")
        try expectEqual(standard.allowNetworkFallback, false, "network fallback is off by default")
        try expectEqual(standard.locale, "en-US", "default locale")
        try expectEqual(SpeechEngineKind.allCases, [.appleOnDevice, .appleNetwork, .modelPack], "engine cases")

        // Default policy: on-device first, then model pack, never network.
        try expectEqual(SpeechEnginePolicy.choose(policy: standard, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: true), .appleOnDevice, "on-device preferred")
        try expectEqual(SpeechEnginePolicy.choose(policy: standard, requestedOnDeviceOnly: false, hasModelPack: true, appleOnDeviceAvailable: true), .appleOnDevice, "on-device beats pack when preferred")
        try expectEqual(SpeechEnginePolicy.choose(policy: standard, requestedOnDeviceOnly: false, hasModelPack: true, appleOnDeviceAvailable: false), .modelPack, "pack fallback when on-device missing")
        try expect(SpeechEnginePolicy.choose(policy: standard, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: false) == nil, "nil when nothing is available")
        try expect(SpeechEnginePolicy.choose(policy: standard, requestedOnDeviceOnly: true, hasModelPack: false, appleOnDeviceAvailable: false) == nil, "on-device only nil without local engine")
        try expectEqual(SpeechEnginePolicy.choose(policy: standard, requestedOnDeviceOnly: true, hasModelPack: true, appleOnDeviceAvailable: false), .modelPack, "on-device only allows a model pack")

        // Network fallback requires explicit opt-in.
        let networkAllowed = SpeechEnginePolicy(preferred: .appleOnDevice, allowNetworkFallback: true, locale: "en-US")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkAllowed, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: false), .appleNetwork, "network used when allowed and local engines missing")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkAllowed, requestedOnDeviceOnly: false, hasModelPack: true, appleOnDeviceAvailable: false), .modelPack, "local pack preferred over network fallback")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkAllowed, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: true), .appleOnDevice, "on-device preferred over allowed network")
        try expect(SpeechEnginePolicy.choose(policy: networkAllowed, requestedOnDeviceOnly: true, hasModelPack: false, appleOnDeviceAvailable: false) == nil, "requestedOnDeviceOnly overrides network fallback")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkAllowed, requestedOnDeviceOnly: true, hasModelPack: true, appleOnDeviceAvailable: false), .modelPack, "requestedOnDeviceOnly still allows pack")

        // Preferred model pack
        let packPreferred = SpeechEnginePolicy(preferred: .modelPack, allowNetworkFallback: false, locale: "en-US")
        try expectEqual(SpeechEnginePolicy.choose(policy: packPreferred, requestedOnDeviceOnly: false, hasModelPack: true, appleOnDeviceAvailable: true), .modelPack, "preferred pack wins")
        try expectEqual(SpeechEnginePolicy.choose(policy: packPreferred, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: true), .appleOnDevice, "preferred pack missing falls back to on-device")
        try expect(SpeechEnginePolicy.choose(policy: packPreferred, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: false) == nil, "preferred pack missing without network is nil")
        let packPreferredNetwork = SpeechEnginePolicy(preferred: .modelPack, allowNetworkFallback: true, locale: "en-US")
        try expectEqual(SpeechEnginePolicy.choose(policy: packPreferredNetwork, requestedOnDeviceOnly: false, hasModelPack: true, appleOnDeviceAvailable: false), .modelPack, "preferred pack beats network")
        try expectEqual(SpeechEnginePolicy.choose(policy: packPreferredNetwork, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: false), .appleNetwork, "pack preferred falls back to allowed network")

        // Preferred Apple network: explicit preference is not blocked by allowNetworkFallback.
        let networkPreferred = SpeechEnginePolicy(preferred: .appleNetwork, allowNetworkFallback: false, locale: "en-US")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkPreferred, requestedOnDeviceOnly: false, hasModelPack: false, appleOnDeviceAvailable: true), .appleNetwork, "explicit network preference used")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkPreferred, requestedOnDeviceOnly: true, hasModelPack: false, appleOnDeviceAvailable: true), .appleOnDevice, "on-device only overrides network preference")
        try expectEqual(SpeechEnginePolicy.choose(policy: networkPreferred, requestedOnDeviceOnly: true, hasModelPack: true, appleOnDeviceAvailable: false), .modelPack, "on-device only falls from network preference to pack")
        try expect(SpeechEnginePolicy.choose(policy: networkPreferred, requestedOnDeviceOnly: true, hasModelPack: false, appleOnDeviceAvailable: false) == nil, "on-device only network preference with nothing local is nil")

        // Locale matching for packs
        let exactPack = try makePack(id: "pack-en-us", language: "en-US", bytes: Data(), urlString: "https://models.example.invalid/en-us.bin")
        let basePack = try makePack(id: "pack-en", language: "en", bytes: Data(), urlString: "https://models.example.invalid/en.bin")
        let neutralPack = try makePack(id: "pack-neutral", language: nil, bytes: Data(), urlString: "https://models.example.invalid/neutral.bin")
        let germanPack = try makePack(id: "pack-de", language: "de-DE", bytes: Data(), urlString: "https://models.example.invalid/de.bin")

        try expect(SpeechEnginePolicy.pack(basePack, supportsLocale: "en-US"), "en pack supports en-US")
        try expect(SpeechEnginePolicy.pack(neutralPack, supportsLocale: "fr-FR"), "nil language is neutral")
        try expect(!SpeechEnginePolicy.pack(germanPack, supportsLocale: "en-US"), "de pack rejects en-US")
        try expectEqual(SpeechEnginePolicy.matchingPack(for: "en-US", in: [germanPack, neutralPack, basePack, exactPack])?.id, "pack-en-us", "exact locale preferred")
        try expectEqual(SpeechEnginePolicy.matchingPack(for: "en-GB", in: [germanPack, basePack])?.id, "pack-en", "base language matches region locale")
        try expect(SpeechEnginePolicy.matchingPack(for: "ja-JP", in: [germanPack]) == nil, "no compatible pack returns nil")
        try expectEqual(SpeechEnginePolicy.matchingPack(for: "ja-JP", in: [germanPack, neutralPack])?.id, "pack-neutral", "neutral pack is a fallback")
    }

    @MainActor
    private static func checkAuthorization() async throws {
        try expectEqual(SpeechAuthorizationState.authorizationState(from: .notDetermined), .notDetermined, "notDetermined mapping")
        try expectEqual(SpeechAuthorizationState.authorizationState(from: .denied), .denied, "denied mapping")
        try expectEqual(SpeechAuthorizationState.authorizationState(from: .restricted), .restricted, "restricted mapping")
        try expectEqual(SpeechAuthorizationState.authorizationState(from: .authorized), .authorized, "authorized mapping")

        try expectEqual(SpeechAuthorizationState(status: SFSpeechRecognizerAuthorizationStatus.notDetermined), .notDetermined, "framework notDetermined mapping")
        try expectEqual(SpeechAuthorizationState(status: SFSpeechRecognizerAuthorizationStatus.denied), .denied, "framework denied mapping")
        try expectEqual(SpeechAuthorizationState(status: SFSpeechRecognizerAuthorizationStatus.restricted), .restricted, "framework restricted mapping")
        try expectEqual(SpeechAuthorizationState(status: SFSpeechRecognizerAuthorizationStatus.authorized), .authorized, "framework authorized mapping")
        try expect(SpeechAuthorizationState.unavailable != SpeechAuthorizationState.authorized, "unavailable is distinct")

        let capabilities = OnDeviceSpeechCapabilities(supportedLocales: ["en-US", "de-DE"], supportsOnDevice: true)
        try expectEqual(capabilities.supportedLocales, ["en-US", "de-DE"], "capabilities keep locales")
        try expectEqual(capabilities.supportsOnDevice, true, "capabilities keep on-device flag")
        try expectEqual(OnDeviceSpeechCapabilities(supportedLocales: [], supportsOnDevice: false), OnDeviceSpeechCapabilities(supportedLocales: [], supportsOnDevice: false), "capabilities equatable")
    }

    // MARK: - Coordinator

    @MainActor
    private static func checkCoordinator() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("SpeechModels", isDirectory: true)
        let payload = Data("coordinator pack bytes".utf8)
        let pack = try makePack(id: "coord-pack", language: "en-US", bytes: payload)
        let installer = SpeechModelInstaller(
            directory: base,
            downloader: FakeModelDownloader(bytes: payload),
            freeSpaceProvider: { _ in 1_000_000 }
        )
        _ = try await installer.install(pack) { _ in }

        let policy = SpeechEnginePolicy(preferred: .modelPack, allowNetworkFallback: false, locale: "en-US")
        let coordinator = LocalSpeechCoordinator(policy: policy, installer: installer, recognizer: OnDeviceSpeechRecognizer())
        try expect(coordinator.engineAvailable(), "coordinator sees the installed pack")
        try expectEqual(coordinator.installedModelPack()?.id, pack.id, "coordinator matches pack by locale")
        let started = await coordinator.startEngine()
        try expectEqual(started, .modelPack, "preferred pack is selected")
        try expectEqual(coordinator.activeEngine, .modelPack, "active engine recorded")
        coordinator.reset()
        try expect(coordinator.activeEngine == nil, "reset clears active engine")

        // With no locale, no pack and no network fallback, choosing returns nil
        // without touching the Speech framework or prompting for permission.
        let emptyPolicy = SpeechEnginePolicy(preferred: .appleOnDevice, allowNetworkFallback: false, locale: "")
        let emptyInstaller = SpeechModelInstaller(
            directory: root.appendingPathComponent("Empty", isDirectory: true),
            downloader: FakeModelDownloader(bytes: Data()),
            freeSpaceProvider: { _ in 0 }
        )
        let emptyCoordinator = LocalSpeechCoordinator(policy: emptyPolicy, installer: emptyInstaller, recognizer: OnDeviceSpeechRecognizer())
        try expect(!emptyCoordinator.engineAvailable(), "no engine available with empty folder and unsupported locale")
        let none = await emptyCoordinator.startEngine()
        try expect(none == nil, "startEngine returns nil when nothing works")
        try expect(emptyCoordinator.activeEngine == nil, "no active engine when nothing works")
    }

    // MARK: - Helpers

    private static func ascii(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        guard range.lowerBound >= 0, range.upperBound <= bytes.count else { return "" }
        return String(decoding: bytes[range], as: UTF8.self)
    }

    private static func leUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func leUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-local-speech-checks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func testURL(_ lastPathComponent: String) throws -> URL {
        guard let url = URL(string: "https://models.example.invalid/packs/\(lastPathComponent)") else {
            throw CheckFailure("could not build test URL for \(lastPathComponent)")
        }
        return url
    }

    private static func makePack(
        id: String = "pack-one",
        name: String = "Pack One",
        version: String = "1.0.0",
        language: String? = "en-US",
        bytes: Data,
        approxBytes: Int64? = nil,
        urlString: String? = nil
    ) throws -> SpeechModelPack {
        let url: URL
        if let urlString {
            guard let parsed = URL(string: urlString) else {
                throw CheckFailure("could not build test URL for \(id)")
            }
            url = parsed
        } else {
            url = try testURL("\(id).bin")
        }
        return SpeechModelPack(
            id: id,
            name: name,
            version: version,
            language: language,
            approxBytes: approxBytes ?? Int64(max(bytes.count, 1)),
            sha256: SpeechModelSha.sha256Hex(of: bytes),
            downloadURL: url,
            license: "MIT"
        )
    }

    private static func packDictionary(
        id: String = "pack-one",
        name: String = "Pack One",
        version: String = "1.0.0",
        language: String? = "en-US",
        approxBytes: Int64 = 2048,
        sha256: String = String(repeating: "a", count: 64),
        downloadURL: String = "https://models.example.invalid/pack-one.bin",
        license: String? = "MIT"
    ) -> [String: Any] {
        var dictionary: [String: Any] = [
            "id": id,
            "name": name,
            "version": version,
            "approxBytes": approxBytes,
            "sha256": sha256,
            "downloadURL": downloadURL,
        ]
        if let language {
            dictionary["language"] = language
        }
        if let license {
            dictionary["license"] = license
        }
        return dictionary
    }

    private static func manifestData(schemaVersion: Int = 1, packDictionaries: [[String: Any]]) throws -> Data {
        let object: [String: Any] = [
            "schemaVersion": schemaVersion,
            "models": packDictionaries,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [])
    }

    @MainActor
    private static func expectInvalidManifest(_ label: String, _ data: Data) async throws {
        try await expectSpeechError(.invalidPack, label) {
            _ = try SpeechModelManifestLoader.parse(data)
        }
    }

    @MainActor
    private static func expectSpeechError(_ expected: SpeechModelError, _ label: String, _ body: () async throws -> Void) async throws {
        do {
            try await body()
            throw CheckFailure("\(label): expected \(expected), but nothing was thrown")
        } catch let error as SpeechModelError {
            try expectEqual(error, expected, label)
        }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []

    func append(_ value: Double) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
