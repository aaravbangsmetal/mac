import CryptoKit
import Foundation
import MacKit
import Synchronization

private final class ScreenMemoryTestClock: @unchecked Sendable {
    private let lock: Mutex<Date>

    init(_ now: Date) {
        self.lock = Mutex(now)
    }

    var now: Date {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}

enum ScreenMemoryChecks {
    @MainActor
    static func register() {
        CheckRunner.shared.add("screen-memory.manager.explicit-capture-and-local-recall") {
            try await explicitCaptureAndLocalRecall()
        }
        CheckRunner.shared.add("screen-memory.manager.invalidates-in-flight-capture") {
            try await invalidatesInFlightCapture()
        }
        CheckRunner.shared.add("screen-memory.manager.disable-deletion-failure") {
            try await disableDeletionFailure()
        }
        CheckRunner.shared.add("screen-memory.crypto.roundtrip-and-tamper") {
            try await cryptoRoundtripAndTamper()
        }
        CheckRunner.shared.add("screen-memory.key-provider.fake") {
            try await fakeKeyProvider()
        }
        CheckRunner.shared.add("screen-memory.store.disabled-rejects-record") {
            try await disabledRejectsRecord()
        }
        CheckRunner.shared.add("screen-memory.store.encrypted-on-disk-and-reopen") {
            try await encryptedOnDiskAndReopen()
        }
        CheckRunner.shared.add("screen-memory.store.search-and-limits") {
            try await searchAndLimits()
        }
        CheckRunner.shared.add("screen-memory.store.retention-purge") {
            try await retentionPurge()
        }
        CheckRunner.shared.add("screen-memory.store.max-entries-eviction") {
            try await maxEntriesEviction()
        }
        CheckRunner.shared.add("screen-memory.store.sensitive-rejected") {
            try await sensitiveRejected()
        }
        CheckRunner.shared.add("screen-memory.store.forget-all") {
            try await forgetAll()
        }
        CheckRunner.shared.add("screen-memory.store.tamper-and-key-failure") {
            try await tamperAndKeyFailure()
        }
        CheckRunner.shared.add("screen-memory.redactor.masks-secrets") {
            try await redactorMasksSecrets()
        }
        CheckRunner.shared.add("screen-memory.recorder.caps") {
            try await recorderCaps()
        }
        CheckRunner.shared.add("screen-memory.settings.defaults-and-persistence") {
            try await settingsDefaultsAndPersistence()
        }
        CheckRunner.shared.add("screen-memory.recall.format-and-caps") {
            try await recallFormatAndCaps()
        }
        CheckRunner.shared.add("screen-memory.redactor.checkpoint-summaries") {
            try await redactorCheckpointSummaries()
        }
    }

    // MARK: - Helpers

    private static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-screen-memory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    private static func removeTemporaryDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private static func makeDefaults(for directory: URL) throws -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: directory.lastPathComponent) else {
            throw CheckFailure("could not create test UserDefaults suite")
        }
        return defaults
    }

    @MainActor
    private static func expectError<T>(
        _ expected: ScreenMemoryError,
        _ message: String,
        _ body: () throws -> T
    ) throws {
        do {
            _ = try body()
            throw CheckFailure("\(message): expected \(expected), got success")
        } catch let error as ScreenMemoryError {
            try expectEqual(error, expected, message)
        } catch {
            throw error
        }
    }

    // MARK: - Checks

    @MainActor
    private static func explicitCaptureAndLocalRecall() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let file = directory.appendingPathComponent(ScreenMemoryStore.fileName)
        let keys = FakeScreenMemoryKeyProvider()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = Mutex(base)
        let manager = ScreenMemoryManager(
            directory: directory, keyProvider: keys, clock: { clock.withLock { $0 } }
        )
        let snapshot = ScreenMemorySnapshot(
            app: "Notes", title: "Build", text: "Deploy failed. token=secret1234", isSensitive: false
        )

        try expectEqual(await manager.settings, ScreenMemorySettings(), "manager starts off")
        var reads = 0
        let disabled = try await manager.capture {
            reads += 1
            return snapshot
        }
        try expect(!disabled && reads == 0, "disabled capture never calls the reader")
        try expectEqual(await manager.recall(query: "deploy"), ScreenMemoryRecall.emptyMessage, "disabled recall")

        try await manager.setEnabled(true)
        try expect(!keys.hasKey && !FileManager.default.fileExists(atPath: file.path), "enabling alone stores nothing")
        try expect(!(try await manager.capture { nil }), "a missing read is skipped")
        try expect(!(try await manager.capture {
            ScreenMemorySnapshot(app: "Notes", title: "Build", text: "deploy secret", isSensitive: true)
        }), "sensitive text is skipped")
        try expect(!(try await manager.capture {
            ScreenMemorySnapshot(app: "Notes", title: "Build", text: "  ", isSensitive: false)
        }), "blank text is skipped")
        try expect(!keys.hasKey && !FileManager.default.fileExists(atPath: file.path), "skipped reads store nothing")

        try expect(try await manager.capture {
            reads += 1
            return snapshot
        }, "explicit capture succeeds")
        try expectEqual(reads, 1, "capture calls the reader once")
        let answer = await manager.recall(query: "deploy")
        try expect(answer.contains("Deploy failed") && answer.contains("[redacted]"), "recall contains redacted text")
        try expect(!answer.contains("secret1234"), "recall omits secret values")

        clock.withLock { $0 = base.addingTimeInterval(61 * 60) }
        try await manager.setRetentionMinutes(0)
        try expectEqual(await manager.recall(query: "deploy"), ScreenMemoryRecall.emptyMessage, "extending retention does not revive expired text")
        try expect(!FileManager.default.fileExists(atPath: file.path), "expired-only store is deleted")

        try expect(try await manager.capture { snapshot }, "capture works again after expiry")
        try await manager.clear()
        try expect((await manager.settings).enabled, "clear keeps memory enabled")
        try expect(!FileManager.default.fileExists(atPath: file.path), "clear deletes stored text")
    }

    @MainActor
    private static func invalidatesInFlightCapture() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let keys = FakeScreenMemoryKeyProvider()
        let manager = ScreenMemoryManager(directory: directory, keyProvider: keys)
        let snapshot = ScreenMemorySnapshot(app: "Notes", title: "Build", text: "stale text", isSensitive: false)
        try await manager.setEnabled(true)

        for disable in [false, true] {
            var actionSucceeded = false
            let captured = try await manager.capture {
                do {
                    if disable {
                        try await manager.setEnabled(false)
                        try await manager.setEnabled(true)
                    } else {
                        try await manager.clear()
                    }
                    actionSucceeded = true
                } catch {
                    return nil
                }
                return snapshot
            }
            try expect(actionSucceeded, "lifecycle change completed during the read")
            try expect(!captured, "the in-flight read cannot repopulate memory")
        }
        try expect(!keys.hasKey, "discarded reads never touch the key provider")
        try expectEqual(await manager.recall(query: "stale"), ScreenMemoryRecall.emptyMessage, "discarded reads stay out of recall")
    }

    @MainActor
    private static func disableDeletionFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let defaults = try makeDefaults(for: directory)
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }
        let file = directory.appendingPathComponent(ScreenMemoryStore.fileName)
        let keys = FakeScreenMemoryKeyProvider()
        let manager = ScreenMemoryManager(directory: directory, keyProvider: keys, defaults: ScreenMemoryDefaults(defaults))
        try await manager.setEnabled(true)
        try expect(try await manager.capture {
            ScreenMemorySnapshot(app: "Notes", title: "Build", text: "stale text", isSensitive: false)
        }, "capture writes a file before disable")

        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        do {
            try await manager.setEnabled(false)
            throw CheckFailure("disable must report the failed deletion")
        } catch ScreenMemoryError.ioFailed {}
        try expect(!(await manager.settings).enabled, "failed deletion still revokes access")
        try expect(!defaults.bool(forKey: ScreenMemoryStore.enabledDefaultsKey), "disabled preference is persisted")
        try expect(files.fileExists(atPath: file.path), "the test left a stale encrypted file")

        let reopened = ScreenMemoryManager(directory: directory, keyProvider: keys, defaults: ScreenMemoryDefaults(defaults))
        try expectEqual(await reopened.recall(query: "stale"), ScreenMemoryRecall.emptyMessage, "stale data stays hidden after restart")
        do {
            try await reopened.setEnabled(true)
            throw CheckFailure("re-enable must retry deletion")
        } catch ScreenMemoryError.ioFailed {}
        try expect(!(await reopened.settings).enabled, "re-enable fails closed")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try await reopened.setEnabled(true)
        try expect(!files.fileExists(atPath: file.path), "retry removes stale data before re-enabling")
        try expectEqual(await reopened.recall(query: "stale"), ScreenMemoryRecall.emptyMessage, "re-enable starts empty")
    }

    @MainActor
    private static func cryptoRoundtripAndTamper() async throws {
        let key = SymmetricKey(size: .bits256)
        let plaintext = Data("A screen excerpt with a token".utf8)

        let first = try ScreenMemoryCrypto.seal(plaintext, key: key)
        let second = try ScreenMemoryCrypto.seal(plaintext, key: key)
        try expect(first != plaintext, "sealed output must differ from plaintext")
        try expect(first != second, "fresh nonce must produce different ciphertexts")
        try expectEqual(first[first.startIndex], ScreenMemoryCrypto.envelopeVersion, "envelope version byte")
        try expectEqual(try ScreenMemoryCrypto.open(first, key: key), plaintext, "roundtrip")

        var tamperedTag = first
        tamperedTag[tamperedTag.index(before: tamperedTag.endIndex)] ^= 0x01
        try expectError(.cryptoFailed, "tampered tag") {
            try ScreenMemoryCrypto.open(tamperedTag, key: key)
        }

        var tamperedBody = first
        let middle = tamperedBody.index(tamperedBody.startIndex, offsetBy: 14)
        tamperedBody[middle] ^= 0x01
        try expectError(.cryptoFailed, "tampered ciphertext") {
            try ScreenMemoryCrypto.open(tamperedBody, key: key)
        }

        try expectError(.cryptoFailed, "empty envelope") {
            try ScreenMemoryCrypto.open(Data(), key: key)
        }

        var truncated = first
        truncated.removeLast()
        try expectError(.cryptoFailed, "truncated envelope") {
            try ScreenMemoryCrypto.open(truncated, key: key)
        }

        let otherKey = SymmetricKey(size: .bits256)
        try expectError(.cryptoFailed, "wrong key") {
            try ScreenMemoryCrypto.open(first, key: otherKey)
        }

        var wrongVersion = first
        wrongVersion[wrongVersion.startIndex] = 2
        try expectError(.cryptoFailed, "wrong envelope version") {
            try ScreenMemoryCrypto.open(wrongVersion, key: key)
        }

        let emptySealed = try ScreenMemoryCrypto.seal(Data(), key: key)
        try expectEqual(try ScreenMemoryCrypto.open(emptySealed, key: key), Data(), "empty plaintext roundtrip")
    }

    @MainActor
    private static func fakeKeyProvider() async throws {
        let provider = FakeScreenMemoryKeyProvider()
        try expectEqual(provider.hasKey, false, "fake provider starts empty")

        let first = try provider.loadKey()
        try expectEqual(first.bitCount, 256, "first load creates a 256-bit key")
        try expectEqual(provider.hasKey, true, "key is held in memory")

        let second = try provider.loadKey()
        let firstBytes = first.withUnsafeBytes { Data($0) }
        let secondBytes = second.withUnsafeBytes { Data($0) }
        try expectEqual(firstBytes, secondBytes, "repeated load returns the same key")
        try expectEqual(firstBytes.count, 32, "key is 32 bytes")

        let replacement = SymmetricKey(size: .bits256)
        try provider.storeKey(replacement)
        let stored = try provider.loadKey()
        let storedBytes = stored.withUnsafeBytes { Data($0) }
        let replacementBytes = replacement.withUnsafeBytes { Data($0) }
        try expectEqual(storedBytes, replacementBytes, "storeKey replaces the key")

        try provider.deleteKey()
        try expectEqual(provider.hasKey, false, "deleteKey removes the key")
        _ = try provider.loadKey()
        try expectEqual(provider.hasKey, true, "load recreates a key after delete")

        provider.simulateUnavailable = true
        try expectError(.keyUnavailable, "unavailable provider load") {
            try provider.loadKey()
        }
        try expectError(.keyUnavailable, "unavailable provider store") {
            try provider.storeKey(replacement)
        }
        try expectError(.keyUnavailable, "unavailable provider delete") {
            try provider.deleteKey()
        }
    }

    @MainActor
    private static func disabledRejectsRecord() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(
            directory: directory,
            keyProvider: keys,
            clock: { Date(timeIntervalSince1970: 1_000) }
        )
        try expectEqual(store.isEnabled, false, "default settings must be off")
        try expectEqual(store.retentionMinutes, 60, "default retention")
        try expectEqual(store.maxEntries, 500, "default max entries")

        let entry = ScreenMemoryEntry(
            timestamp: Date(timeIntervalSince1970: 1_000),
            app: "Notes",
            windowTitle: "Draft",
            text: "hello",
            isSensitive: false
        )
        try expectError(.disabled, "record while disabled") {
            try store.record(entry)
        }
        try expect(!FileManager.default.fileExists(atPath: store.fileURL.path), "disabled store must not create a file")
        try expectEqual(keys.hasKey, false, "disabled store must not touch the key provider")
        try expectEqual(try store.recent(), [], "disabled store has no entries")
        try expectError(.disabled, "record remains disabled") {
            try store.record(entry)
        }
    }

    @MainActor
    private static func encryptedOnDiskAndReopen() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let defaults = try makeDefaults(for: directory)
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }

        let clock = ScreenMemoryTestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now }, defaults: ScreenMemoryDefaults(defaults))
        store.isEnabled = true

        let plaintext = "Invoice 42 total is 19.99 for unique-marker-7391"
        let recorded = try store.record(
            ScreenMemoryEntry(
                timestamp: clock.now,
                app: "Numbers",
                windowTitle: "Budget",
                text: plaintext,
                isSensitive: false
            )
        )
        try expectEqual(recorded.text, plaintext, "short clean text stored unchanged")
        try expectEqual(try store.stats().count, 1, "one entry stored")

        let onDisk = try Data(contentsOf: store.fileURL)
        try expect(!onDisk.isEmpty, "encrypted file exists")
        try expect(onDisk.range(of: Data("unique-marker-7391".utf8)) == nil, "on-disk bytes must not contain plaintext text")
        try expect(onDisk.range(of: Data("Invoice 42".utf8)) == nil, "on-disk bytes must not contain plaintext words")
        try expect(onDisk.range(of: Data("Numbers".utf8)) == nil, "on-disk bytes must not contain plaintext app name")
        try expect(onDisk.range(of: Data("Budget".utf8)) == nil, "on-disk bytes must not contain plaintext title")
        try expectEqual(onDisk[onDisk.startIndex], ScreenMemoryCrypto.envelopeVersion, "file starts with envelope version")

        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        try expectEqual(permissions, 0o600, "memory file permissions")

        let reopened = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now }, defaults: ScreenMemoryDefaults(defaults))
        try reopened.load()
        let found = try reopened.search("unique-marker-7391")
        try expectEqual(found.count, 1, "search after reopen finds the entry")
        try expectEqual(found.first?.id, recorded.id, "entry id survives reopen")
        try expectEqual(found.first?.text, plaintext, "entry text survives reopen")
        try expectEqual(try reopened.recent(limit: 5).count, 1, "recent after reopen")
        try expectEqual(try reopened.stats().oldest, clock.now, "oldest timestamp after reopen")
        try expectEqual(try reopened.stats().newest, clock.now, "newest timestamp after reopen")

        reopened.isEnabled = true
        try reopened.record(
            ScreenMemoryEntry(
                timestamp: clock.now.addingTimeInterval(1),
                app: "Notes",
                windowTitle: "Overwrite",
                text: "second-entry-marker",
                isSensitive: false
            )
        )
        let overwrittenAttributes = try FileManager.default.attributesOfItem(atPath: reopened.fileURL.path)
        let overwrittenPermissions = (overwrittenAttributes[.posixPermissions] as? NSNumber)?.intValue
        try expectEqual(overwrittenPermissions, 0o600, "memory file permissions after overwrite")
        let overwrittenData = try Data(contentsOf: reopened.fileURL)
        try expect(overwrittenData.range(of: Data("second-entry-marker".utf8)) == nil, "overwritten file stays encrypted")
    }

    @MainActor
    private static func searchAndLimits() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let base = Date(timeIntervalSince1970: 1_700_100_000)
        let clock = ScreenMemoryTestClock(base)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now })
        store.isEnabled = true

        let entries: [(Double, String, String, String)] = [
            (0, "Safari", "Error page", "Connection refused while loading dashboard"),
            (10, "Notes", "Meeting", "Budget review notes for the quarter"),
            (20, "Terminal", "Build", "error: missing dependency error"),
            (30, "Mail", "Inbox", "Connection error report from the team"),
        ]
        for item in entries {
            try store.record(
                ScreenMemoryEntry(
                    timestamp: base.addingTimeInterval(item.0),
                    app: item.1,
                    windowTitle: item.2,
                    text: item.3,
                    isSensitive: false
                )
            )
        }

        let errors = try store.search("error")
        try expectEqual(errors.count, 3, "single token matches app, title and text")
        try expectEqual(errors.map(\.app), ["Mail", "Terminal", "Safari"], "matches are newest first")

        let upper = try store.search("ERROR")
        try expectEqual(upper.map(\.app), ["Mail", "Terminal", "Safari"], "search is case-insensitive")

        let both = try store.search("budget review")
        try expectEqual(both.map(\.app), ["Notes"], "all tokens must match when an exact match exists")

        let narrow = try store.search("error missing")
        try expectEqual(narrow.map(\.app), ["Terminal"], "AND-ish prefers entries containing every token")

        let limited = try store.search("error", limit: 2)
        try expectEqual(limited.map(\.app), ["Mail", "Terminal"], "limit keeps newest matches")

        try expectEqual(try store.search("nonexistent-token").count, 0, "no match returns empty")
        try expectEqual(try store.search("").count, 0, "empty query returns empty")
        try expectEqual(try store.search("error", limit: 0).count, 0, "zero limit returns empty")

        let recent = try store.recent(limit: 10)
        try expectEqual(recent.map(\.app), ["Mail", "Terminal", "Notes", "Safari"], "recent is newest first")
        try expectEqual(try store.recent(limit: 1).map(\.app), ["Mail"], "recent honours limit")
    }

    @MainActor
    private static func retentionPurge() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let defaults = try makeDefaults(for: directory)
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }

        let base = Date(timeIntervalSince1970: 1_700_200_000)
        let clock = ScreenMemoryTestClock(base)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now }, defaults: ScreenMemoryDefaults(defaults))
        store.isEnabled = true
        store.retentionMinutes = 60

        try store.record(
            ScreenMemoryEntry(
                timestamp: base,
                app: "Notes",
                windowTitle: "Old",
                text: "old-entry-alpha",
                isSensitive: false
            )
        )
        try expectEqual(try store.search("old-entry-alpha").count, 1, "fresh entry is searchable")

        clock.now = base.addingTimeInterval(61 * 60)
        try expectEqual(try store.search("old-entry-alpha").count, 0, "expired entries are not searchable")
        try expectEqual(try store.recent().count, 0, "expired entries are not recent")
        try expectEqual(try store.stats().count, 0, "expired entries are not counted")

        try store.purgeExpired()
        try expectEqual(try store.stats().count, 0, "purge keeps store empty")

        let reopened = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now }, defaults: ScreenMemoryDefaults(defaults))
        try reopened.load()
        try expectEqual(try reopened.stats().count, 0, "purge persisted the removal")

        let fresh = try store.record(
            ScreenMemoryEntry(
                timestamp: clock.now,
                app: "Notes",
                windowTitle: "New",
                text: "fresh-entry-beta",
                isSensitive: false
            )
        )
        try expectEqual(try store.search("fresh-entry-beta").count, 1, "fresh entry stored after purge")
        try expectEqual(try store.stats().count, 1, "only fresh entry remains")

        clock.now = base.addingTimeInterval(62 * 60)
        try store.purgeExpired()
        try expectEqual(try store.stats().count, 1, "fresh entry is still inside retention")
        try expectEqual(try store.recent().first?.id, fresh.id, "fresh entry remains after second purge")

        store.retentionMinutes = 0
        clock.now = base.addingTimeInterval(100 * 24 * 60 * 60)
        try store.purgeExpired()
        try expectEqual(try store.stats().count, 1, "zero retention keeps entries until cleared")
        try expectEqual(try store.recent().first?.id, fresh.id, "kept entry is still present")
    }

    @MainActor
    private static func maxEntriesEviction() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let defaults = try makeDefaults(for: directory)
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }

        let base = Date(timeIntervalSince1970: 1_700_300_000)
        let clock = ScreenMemoryTestClock(base)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now }, defaults: ScreenMemoryDefaults(defaults))
        store.isEnabled = true
        store.maxEntries = 3

        let markers = ["oldestmarker", "secondmarker", "thirdmarker", "fourthmarker", "newestmarker"]
        for (index, marker) in markers.enumerated() {
            try store.record(
                ScreenMemoryEntry(
                    timestamp: base.addingTimeInterval(Double(index)),
                    app: "App\(index)",
                    windowTitle: "Window \(index)",
                    text: marker,
                    isSensitive: false
                )
            )
        }

        try expectEqual(try store.stats().count, 3, "maxEntries caps stored count")
        try expectEqual(
            try store.recent(limit: 10).map(\.text),
            ["newestmarker", "fourthmarker", "thirdmarker"],
            "oldest entries are evicted first"
        )
        try expectEqual(try store.search("oldestmarker").count, 0, "oldest entry evicted")
        try expectEqual(try store.search("secondmarker").count, 0, "second oldest entry evicted")
        try expectEqual(try store.search("newestmarker").count, 1, "newest entry kept")

        let reopened = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now }, defaults: ScreenMemoryDefaults(defaults))
        try reopened.load()
        try expectEqual(try reopened.stats().count, 3, "eviction persisted")
        try expectEqual(try reopened.recent(limit: 10).first?.text, "newestmarker", "newest entry persisted")
    }

    @MainActor
    private static func sensitiveRejected() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let base = Date(timeIntervalSince1970: 1_700_400_000)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base })
        store.isEnabled = true

        try expect(
            ScreenMemoryRecorder.entry(
                app: "Safari",
                title: "Login",
                text: "hunter2 in a secure field",
                isSensitive: true,
                at: base
            ) == nil,
            "recorder returns nil for sensitive content"
        )

        let secret = ScreenMemoryEntry(
            timestamp: base,
            app: "Safari",
            windowTitle: "Login",
            text: "hunter2 in a secure field",
            isSensitive: true
        )
        try expectError(.sensitiveContent, "store rejects sensitive entries") {
            try store.record(secret)
        }
        try expectEqual(try store.stats().count, 0, "sensitive entry was not stored")
        try expect(!FileManager.default.fileExists(atPath: store.fileURL.path), "rejected entry writes no file")
    }

    @MainActor
    private static func forgetAll() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let base = Date(timeIntervalSince1970: 1_700_500_000)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base })
        store.isEnabled = true

        let first = try store.record(
            ScreenMemoryEntry(
                timestamp: base,
                app: "Notes",
                windowTitle: "Old",
                text: "firstforgottenmarker",
                isSensitive: false
            )
        )
        try expect(FileManager.default.fileExists(atPath: store.fileURL.path), "file exists before forget")
        try expectEqual(try store.recent().first?.id, first.id, "entry present before forget")

        try store.forgetAll()
        try expect(!FileManager.default.fileExists(atPath: store.fileURL.path), "forgetAll deletes the file")
        try expectEqual(try store.recent().count, 0, "forgetAll clears memory")
        try expectEqual(try store.search("firstforgottenmarker").count, 0, "forgotten text is not searchable")
        try expectEqual(try store.stats().count, 0, "stats empty after forgetAll")
        try expectEqual(store.isEnabled, true, "forgetAll keeps settings")
        try expectEqual(keys.hasKey, true, "forgetAll keeps the key")

        let second = try store.record(
            ScreenMemoryEntry(
                timestamp: base.addingTimeInterval(1),
                app: "Notes",
                windowTitle: "New",
                text: "secondrecordedmarker",
                isSensitive: false
            )
        )
        try expectEqual(try store.recent().first?.id, second.id, "recording works after forgetAll")
        try expectEqual(try store.search("firstforgottenmarker").count, 0, "old entry stays gone")
    }

    @MainActor
    private static func tamperAndKeyFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let defaults = try makeDefaults(for: directory)
        defer { defaults.removePersistentDomain(forName: directory.lastPathComponent) }

        let base = Date(timeIntervalSince1970: 1_700_600_000)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base }, defaults: ScreenMemoryDefaults(defaults))
        store.isEnabled = true
        try store.record(
            ScreenMemoryEntry(
                timestamp: base,
                app: "Notes",
                windowTitle: "Private",
                text: "tamper-original-marker",
                isSensitive: false
            )
        )

        var bytes = try Data(contentsOf: store.fileURL)
        let last = bytes.index(before: bytes.endIndex)
        bytes[last] ^= 0x40
        try bytes.write(to: store.fileURL, options: .atomic)

        let tampered = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base }, defaults: ScreenMemoryDefaults(defaults))
        try expectError(.cryptoFailed, "tampered load") {
            try tampered.load()
        }
        try expectError(.cryptoFailed, "tampered search") {
            _ = try tampered.search("tamper")
        }
        try expectError(.cryptoFailed, "tampered recent") {
            _ = try tampered.recent()
        }
        try expectError(.cryptoFailed, "tampered stats") {
            _ = try tampered.stats()
        }

        try tampered.forgetAll()
        try expectEqual(try tampered.recent().count, 0, "forgetAll clears a tampered store")
        try expect(!FileManager.default.fileExists(atPath: tampered.fileURL.path), "forgetAll removes tampered file")

        let missing = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base }, defaults: ScreenMemoryDefaults(defaults))
        try missing.load()
        try expectEqual(try missing.stats().count, 0, "missing file loads as empty")

        let blockedDirectory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(blockedDirectory) }
        let blockedKeys = FakeScreenMemoryKeyProvider()
        blockedKeys.simulateUnavailable = true
        let blocked = ScreenMemoryStore(directory: blockedDirectory, keyProvider: blockedKeys, clock: { base })
        blocked.isEnabled = true

        try blocked.load()
        try expectEqual(try blocked.stats().count, 0, "missing file loads without touching the key")

        try expectError(.keyUnavailable, "unavailable key on record") {
            try blocked.record(
                ScreenMemoryEntry(
                    timestamp: base,
                    app: "Notes",
                    windowTitle: "Blocked",
                    text: "must-not-fall-back-to-plaintext",
                    isSensitive: false
                )
            )
        }
        try expect(
            !FileManager.default.fileExists(atPath: blocked.fileURL.path),
            "key failure must not create a plaintext or partial file"
        )
        try expectEqual(try blocked.stats().count, 0, "failed record leaves no entries")
    }

    @MainActor
    private static func redactorMasksSecrets() async throws {
        // Synthetic samples are assembled at runtime so the repository never contains
        // anything that looks like a live credential or private key.
        let pemHeader = ["-----BEGIN", "PRIVATE", "KEY-----"].joined(separator: " ")
        let pemFooter = ["-----END", "PRIVATE", "KEY-----"].joined(separator: " ")
        let cardGroups = ["4111", "1111", "1111", "1111"]
        let secrets: [String] = [
            ["sk", "1234567890abcdefTOKEN"].joined(separator: "-"),
            ["ghp", "abcdefghijklmnopqrstuvwxyz0123456789"].joined(separator: "_"),
            "AIza" + "SyA1234567890abcdefghijklmnopqrstuv",
            ["xoxb", "1234567890", "abcdefghijklmnop"].joined(separator: "-"),
            ["Bearer", "eyJhbGciOiJIUzI1NiJ9", "payload", "signature"].joined(separator: " "),
            "password=" + "hunter2secret",
            "api_key: " + "\"abcd1234efgh5678\"",
            "alice" + "@" + "example.com",
            cardGroups.joined(separator: " "),
            ["1234", "5678", "9012", "3456"].joined(separator: "-"),
            [pemHeader, "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC", pemFooter].joined(separator: "\n"),
        ]
        for (index, secret) in secrets.enumerated() {
            let redacted = ScreenMemoryRedactor.redact(secret)
            try expect(redacted.contains("[redacted]"), "secret sample \(index) was not redacted")
            try expect(redacted != secret, "secret sample \(index) unchanged")
        }

        let bearerToken = "abcdef123456.xyz"
        let bearer = ScreenMemoryRedactor.redact(
            "Authorization: " + ["Bearer", bearerToken].joined(separator: " ")
        )
        try expect(bearer.contains("[redacted]"), "authorization header is redacted")
        try expect(!bearer.contains(bearerToken), "bearer token value is gone")

        let cardDigits = cardGroups.joined()
        let email = ["bob", "example.org"].joined(separator: "@")
        let mixed = ScreenMemoryRedactor.redact(
            ["key=abcd1234", "secret: s3cr3tvalue", "mail " + email, "card " + cardDigits].joined(separator: " ")
        )
        try expect(mixed.contains("key=[redacted]"), "key assignment masked")
        try expect(mixed.contains("secret: [redacted]"), "secret assignment masked")
        try expect(!mixed.contains(email), "email masked")
        try expect(!mixed.contains(cardDigits), "card number masked")

        let pemBody = "QUJDREVGRw=="
        let pem = ScreenMemoryRedactor.redact(
            "before\n" + pemHeader + "\n" + pemBody + "\n" + pemFooter + "\nafter"
        )
        try expect(!pem.contains(pemBody), "PEM body removed")
        try expect(pem.contains("before") && pem.contains("after"), "text around PEM stays readable")

        let json = ScreenMemoryRedactor.redact("{\"password\": \"hunter2\", \"user\": \"alice\"}")
        try expect(!json.contains("hunter2"), "JSON password value masked")
        try expect(json.contains("\"password\": \"[redacted]\""), "JSON password keeps its structure")
        try expect(json.contains("alice"), "ordinary JSON fields stay readable")
        try expectEqual(ScreenMemoryRedactor.redact(json), json, "JSON redaction is idempotent")

        let singleQuoted = ScreenMemoryRedactor.redact("token='abc123xyz'")
        try expect(!singleQuoted.contains("abc123xyz"), "single-quoted value masked")
        try expect(singleQuoted.contains("token='[redacted]'"), "single-quoted value keeps quotes")

        let clean = "The report shows 3 errors on page 2 in task-based mode."
        try expectEqual(ScreenMemoryRedactor.redact(clean), clean, "ordinary text is unchanged")
        try expectEqual(ScreenMemoryRedactor.redact(""), "", "empty text is unchanged")
        try expectEqual(
            ScreenMemoryRedactor.redact(mixed),
            mixed,
            "redaction is idempotent"
        )
    }

    @MainActor
    private static func recorderCaps() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_234)
        let longText = String(repeating: "abcdefghij", count: 600)
        let longApp = String(repeating: "A", count: 500)
        let longTitle = String(repeating: "T", count: 500)

        guard let entry = ScreenMemoryRecorder.entry(
            app: longApp,
            title: longTitle,
            text: longText,
            isSensitive: false,
            at: timestamp
        ) else {
            throw CheckFailure("recorder should return an entry for non-empty text")
        }
        try expectEqual(entry.text.utf8.count, 2048, "text capped at 2 KiB")
        try expectEqual(entry.app.count, 200, "app capped at 200 characters")
        try expectEqual(entry.windowTitle.count, 200, "title capped at 200 characters")
        try expectEqual(entry.timestamp, timestamp, "timestamp preserved")
        try expectEqual(entry.isSensitive, false, "stored entry is not sensitive")

        let multibyte = String(repeating: "é", count: 2_000)
        guard let multibyteEntry = ScreenMemoryRecorder.entry(
            app: "Notes",
            title: "Accents",
            text: multibyte,
            isSensitive: false,
            at: timestamp
        ) else {
            throw CheckFailure("recorder should return an entry for multibyte text")
        }
        try expect(multibyteEntry.text.utf8.count <= 2048, "multibyte text capped at 2 KiB")
        try expectEqual(multibyteEntry.text.utf8.count, 2048, "multibyte text fills the cap on a character boundary")
        try expect(multibyteEntry.text.allSatisfy { $0 == "é" }, "multibyte truncation keeps whole characters")

        try expect(
            ScreenMemoryRecorder.entry(app: "Notes", title: "Blank", text: "  \n\t ", isSensitive: false, at: timestamp) == nil,
            "empty text returns nil"
        )
        try expect(
            ScreenMemoryRecorder.entry(app: "Notes", title: "Secret", text: "text", isSensitive: true, at: timestamp) == nil,
            "sensitive text returns nil"
        )

        guard let secretEntry = ScreenMemoryRecorder.entry(
            app: "Terminal",
            title: "Config",
            text: "token=supersecret123456 and more text",
            isSensitive: false,
            at: timestamp
        ) else {
            throw CheckFailure("recorder should return an entry for a non-sensitive excerpt")
        }
        try expect(!secretEntry.text.contains("supersecret123456"), "recorder redacts secrets")
        try expect(secretEntry.text.contains("[redacted]"), "recorder keeps the redaction marker")
    }

    @MainActor
    private static func settingsDefaultsAndPersistence() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let base = Date(timeIntervalSince1970: 1_700_700_000)
        let memoryKeys = FakeScreenMemoryKeyProvider()
        let inMemory = ScreenMemoryStore(directory: directory, keyProvider: memoryKeys, clock: { base })
        try expectEqual(inMemory.isEnabled, false, "in-memory settings start disabled")
        try expectEqual(inMemory.retentionMinutes, 60, "in-memory default retention")
        try expectEqual(inMemory.maxEntries, 500, "in-memory default max entries")

        inMemory.isEnabled = true
        inMemory.retentionMinutes = 15
        inMemory.maxEntries = 12
        try expectEqual(inMemory.isEnabled, true, "in-memory enabled setter")
        try expectEqual(inMemory.retentionMinutes, 15, "in-memory retention setter")
        try expectEqual(inMemory.maxEntries, 12, "in-memory max entries setter")

        let freshInMemory = ScreenMemoryStore(
            directory: directory,
            keyProvider: FakeScreenMemoryKeyProvider(),
            clock: { base }
        )
        try expectEqual(freshInMemory.isEnabled, false, "nil defaults are in-memory only")
        try expectEqual(freshInMemory.retentionMinutes, 60, "nil defaults keep default retention")
        try expectEqual(freshInMemory.maxEntries, 500, "nil defaults keep default max entries")

        let suiteName = "mac.screenMemory.checks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure("could not create test UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keys = FakeScreenMemoryKeyProvider()
        let first = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base }, defaults: ScreenMemoryDefaults(defaults))
        try expectEqual(first.isEnabled, false, "defaults start OFF")
        try expectEqual(first.retentionMinutes, 60, "default retention from defaults")
        try expectEqual(first.maxEntries, 500, "default max entries from defaults")

        first.isEnabled = true
        first.retentionMinutes = 480
        first.maxEntries = 42

        let second = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { base }, defaults: ScreenMemoryDefaults(defaults))
        try expectEqual(second.isEnabled, true, "enabled persists in defaults")
        try expectEqual(second.retentionMinutes, 480, "retention persists in defaults")
        try expectEqual(second.maxEntries, 42, "max entries persists in defaults")
        try expectEqual(defaults.bool(forKey: "mac.screenMemory.enabled"), true, "enabled defaults key")
        try expectEqual(defaults.integer(forKey: "mac.screenMemory.retentionMinutes"), 480, "retention defaults key")
        try expectEqual(defaults.integer(forKey: "mac.screenMemory.maxEntries"), 42, "max entries defaults key")

        try second.record(
            ScreenMemoryEntry(
                timestamp: base,
                app: "Notes",
                windowTitle: "Persisted",
                text: "clear-on-disable-marker",
                isSensitive: false
            )
        )
        try expect(FileManager.default.fileExists(atPath: second.fileURL.path), "file exists before disable")
        second.isEnabled = false
        try expectEqual(second.isEnabled, false, "disable persists")
        try expect(!FileManager.default.fileExists(atPath: second.fileURL.path), "disabling clears stored entries")
        try expectEqual(try second.recent().count, 0, "disabled store is empty")
        try expectEqual(keys.hasKey, true, "disabling keeps the key")
    }

    @MainActor
    private static func recallFormatAndCaps() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }

        let base = Date(timeIntervalSince1970: 1_700_800_000)
        let clock = ScreenMemoryTestClock(base)
        let keys = FakeScreenMemoryKeyProvider()
        let store = ScreenMemoryStore(directory: directory, keyProvider: keys, clock: { clock.now })
        let recall = ScreenMemoryRecall(store: store)

        let disabledAnswer = await recall.recall(query: "error", now: base)
        try expectEqual(disabledAnswer, "Nothing stored...", "disabled recall returns empty message")
        try expect(
            recall.remember(app: "Notes", title: "T", text: "error alpha", isSensitive: false, at: base) == nil,
            "remember does nothing when disabled"
        )

        store.isEnabled = true

        _ = try store.record(
            ScreenMemoryEntry(
                timestamp: base.addingTimeInterval(-120),
                app: "Safari",
                windowTitle: "Console",
                text: "The error said: password=[redacted] was not allowed",
                isSensitive: false
            )
        )
        _ = try store.record(
            ScreenMemoryEntry(
                timestamp: base,
                app: "Terminal",
                windowTitle: "Build",
                text: "error: connection refused\nretry failed",
                isSensitive: false
            )
        )

        let answer = await recall.recall(query: "error", now: base)
        try expect(answer.contains("[2m ago] Safari — Console:"), "relative age and header format")
        try expect(answer.contains("[0s ago] Terminal — Build:"), "fresh entry format")
        try expect(answer.contains("[redacted]"), "redaction marker preserved")
        try expect(answer.contains("connection refused retry failed"), "newlines collapsed in excerpt")
        try expect(answer.contains("\n"), "multiple results are on separate lines")

        try expect(
            recall.remember(app: "Login", title: "Password", text: "error hunter2", isSensitive: true, at: base) == nil,
            "sensitive remember returns nil"
        )
        let remembered = recall.remember(
            app: "Mail",
            title: "Inbox",
            text: "error invoice attached",
            isSensitive: false,
            at: base.addingTimeInterval(1)
        )
        try expect(remembered != nil, "remember stores when enabled")
        let rememberedAnswer = await recall.recall(query: "invoice", now: base.addingTimeInterval(61))
        try expect(rememberedAnswer.contains("[1m ago] Mail — Inbox:"), "remembered entry is recalled")

        let noMatch = await recall.recall(query: "zzzz-nothing", now: base)
        try expectEqual(noMatch, "Nothing stored...", "no match returns empty message")

        for index in 0..<8 {
            let text = "ERROR cluster-\(index) " + String(repeating: "detail ", count: 50)
            _ = try store.record(
                ScreenMemoryEntry(
                    timestamp: base.addingTimeInterval(Double(index + 2)),
                    app: "App\(index)",
                    windowTitle: "Window \(index)",
                    text: text,
                    isSensitive: false
                )
            )
        }
        let capped = await recall.recall(query: "ERROR", now: base.addingTimeInterval(10))
        let lines = capped.components(separatedBy: "\n").filter { !$0.isEmpty }
        try expect(lines.count <= 6, "recall caps entries at 6")
        try expect(capped.count <= 1200, "recall caps characters at 1200")
        try expect(!capped.isEmpty, "recall with many matches is not empty")

        recall.clear()
        let afterClear = await recall.recall(query: "ERROR", now: base.addingTimeInterval(10))
        try expectEqual(afterClear, "Nothing stored...", "clear empties memory")
    }

    /// Task checkpoint summaries reuse the screen-memory redactor, so the same
    /// shapes must be masked before anything is stored or offered to a model.
    @MainActor
    private static func redactorCheckpointSummaries() async throws {
        let samples: [(String, String)] = [
            ("Finish report password: hunter2 and send", "hunter2"),
            ("Login token=abc123 then continue", "abc123"),
            ("Mail alice" + "@" + "example.com about the draft", "alice" + "@" + "example.com"),
            ("Key sk" + "-1234567890abcdefTOKEN", "1234567890abcdefTOKEN"),
            (["Bearer", "eyJhbGciOiJIUzI1NiJ9"].joined(separator: " ") + " call the API", "eyJhbGciOiJIUzI1NiJ9"),
        ]
        for (raw, secret) in samples {
            let redacted = ScreenMemoryRedactor.redact(raw)
            try expect(!redacted.contains(secret), "checkpoint-shaped secret removed")
            try expect(redacted.contains(ScreenMemoryRedactor.placeholder), "redaction marker present")
        }
        let safe = "Scroll the report and open the summary"
        try expectEqual(ScreenMemoryRedactor.redact(safe), safe, "ordinary summary left untouched")
        try expectEqual(ScreenMemoryRedactor.redact(""), "", "empty text unchanged")
    }
}
