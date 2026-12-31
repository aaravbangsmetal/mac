import CryptoKit
import Foundation

public enum SpeechModelError: Error, Equatable, Sendable {
    case invalidPack
    case alreadyInstalled
    case downloadFailed
    case checksumMismatch
    case insufficientSpace
    case ioFailed
    case notInstalled
}

/// Streams a file from `url` into `destination`, reporting progress in 0...1.
public protocol SpeechModelDownloading: Sendable {
    func download(from url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws
}

/// SHA-256 helpers. Files are hashed in 1 MiB chunks so a multi-hundred-megabyte
/// model never has to fit in memory.
public enum SpeechModelSha {
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw SpeechModelError.ioFailed
        }
        var hasher = SHA256()
        do {
            while true {
                let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw SpeechModelError.ioFailed
        }
        return hexString(hasher.finalize())
    }

    public static func sha256Hex(of data: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: data)
        return hexString(hasher.finalize())
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        let table = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(table[Int(byte >> 4)])
            bytes.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Real downloader built on `URLSessionDownloadTask` with progress from the
/// delegate. HTTPS only, a 60 s idle timeout by default, and the response's
/// Content-Length must be present and match the number of bytes installed.
public struct URLSessionModelDownloader: SpeechModelDownloading {
    public let timeout: TimeInterval

    public init(timeout: TimeInterval = 60) {
        self.timeout = timeout
    }

    public func download(from url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard SpeechModelPack.isValidDownloadURL(url) else { throw SpeechModelError.invalidPack }

        let delegate = ModelDownloadDelegate(destination: destination, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = max(timeout * 30, 300)
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "Mac.SpeechModelDownload"
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let task = session.downloadTask(with: request)

        try await withTaskCancellationHandler {
            try await delegate.run(task)
        } onCancel: {
            task.cancel()
        }
    }
}

private final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destination: URL
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var expectedBytes: Int64 = -1
    private var responseFailure: SpeechModelError?
    private var completed = false

    init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    func run(_ task: URLSessionDownloadTask) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }
    }

    /// The response only becomes available through the task on a download
    /// delegate, so status and Content-Length are checked from `task.response`.
    private func evaluate(_ task: URLSessionTask) -> (failure: SpeechModelError?, expected: Int64) {
        guard let http = task.response as? HTTPURLResponse else {
            return (.downloadFailed, -1)
        }
        guard (200..<300).contains(http.statusCode) else {
            return (.downloadFailed, -1)
        }
        let expected = http.expectedContentLength
        guard expected > 0 else {
            // A missing or zero Content-Length cannot be verified safely.
            return (.downloadFailed, -1)
        }
        return (nil, expected)
    }

    private func absorb(_ evaluation: (failure: SpeechModelError?, expected: Int64)) -> (failure: SpeechModelError?, expected: Int64) {
        lock.lock()
        if responseFailure == nil {
            responseFailure = evaluation.failure
        }
        if expectedBytes <= 0 {
            expectedBytes = evaluation.expected
        }
        let failure = responseFailure
        let expected = expectedBytes
        lock.unlock()
        return (failure, expected)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let evaluation = absorb(evaluate(downloadTask))
        guard evaluation.failure == nil, evaluation.expected > 0 else { return }
        let fraction = min(max(Double(totalBytesWritten) / Double(evaluation.expected), 0), 1)
        progress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let evaluation = absorb(evaluate(downloadTask))
        if let failure = evaluation.failure {
            finish(.failure(failure))
            return
        }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value,
                  size > 0,
                  size == evaluation.expected
            else {
                finish(.failure(SpeechModelError.downloadFailed))
                return
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(()))
        } catch {
            finish(.failure(SpeechModelError.ioFailed))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let alreadyCompleted = completed
        let failure = responseFailure
        lock.unlock()
        if alreadyCompleted { return }
        if let failure {
            finish(.failure(failure))
            return
        }
        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(SpeechModelError.downloadFailed))
            }
            return
        }
        // The download delegate callback should have completed first.
        finish(.failure(SpeechModelError.downloadFailed))
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !completed, let continuation else {
            lock.unlock()
            return
        }
        completed = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: result)
    }
}

/// In-memory downloader for checks and previews. Writes the configured bytes to
/// the destination (creating its parent directory) and reports progress steps.
public final class FakeModelDownloader: SpeechModelDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: Data
    private let failure: SpeechModelError?
    private let progressSteps: [Double]
    private var recordedURLs: [URL] = []

    public init(bytes: Data = Data(), failure: SpeechModelError? = nil, progressSteps: [Double] = [0.5, 1.0]) {
        self.bytes = bytes
        self.failure = failure
        self.progressSteps = progressSteps
    }

    public var downloadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedURLs.count
    }

    public var requestedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recordedURLs
    }

    private func record(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        recordedURLs.append(url)
    }

    public func download(from url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        record(url)

        if let failure {
            throw failure
        }
        do {
            let parent = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try bytes.write(to: destination, options: .atomic)
        } catch {
            throw SpeechModelError.ioFailed
        }
        for step in progressSteps {
            progress(min(max(step, 0), 1))
        }
    }
}

/// One entry in `installed.json`.
public struct InstalledSpeechModel: Codable, Equatable, Sendable, Identifiable {
    public var pack: SpeechModelPack
    public var installedAt: Date

    public var id: String { pack.id }

    public init(pack: SpeechModelPack, installedAt: Date) {
        self.pack = pack
        self.installedAt = installedAt
    }
}

private struct InstalledIndex: Codable {
    var schemaVersion: Int
    var installed: [InstalledSpeechModel]
}

/// Installs, verifies and removes speech model packs under a base directory.
///
/// Layout:
/// ```
/// <base>/installed.json
/// <base>/<pack-id>/pack.json
/// <base>/<pack-id>/model.bin
/// ```
/// Every install downloads into a hidden temporary directory inside `<base>`,
/// verifies the whole file's SHA-256, writes `pack.json`, and only then moves the
/// directory into place with a single rename. Nothing is ever executed.
@MainActor
public final class SpeechModelInstaller {
    public static let maximumInstalledModels = 50
    public static let indexFileName = "installed.json"
    public static let packFileName = "pack.json"
    public static let modelFileName = "model.bin"

    public let directory: URL
    private let downloader: any SpeechModelDownloading
    private let freeSpaceProvider: (URL) -> Int64
    private let clock: () -> Date

    public init(
        directory: URL = SpeechModelInstaller.defaultDirectory,
        downloader: any SpeechModelDownloading = URLSessionModelDownloader(),
        freeSpaceProvider: @escaping (URL) -> Int64 = { SpeechModelInstaller.defaultFreeSpace(at: $0) },
        clock: @escaping () -> Date = { Date() }
    ) {
        self.directory = directory
        self.downloader = downloader
        self.freeSpaceProvider = freeSpaceProvider
        self.clock = clock
    }

    /// `~/Library/Application Support/Mac/SpeechModels`.
    public nonisolated static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Mac", isDirectory: true)
            .appendingPathComponent("SpeechModels", isDirectory: true)
    }

    /// Free space available for the volume containing `url`, walking up to the
    /// nearest existing ancestor when the base directory has not been created yet.
    public nonisolated static func defaultFreeSpace(at url: URL) -> Int64 {
        var probe = url
        let fileManager = FileManager.default
        while !fileManager.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage
        else {
            return 0
        }
        return max(0, capacity)
    }

    /// Bytes that must be free before installing a pack of `approxBytes`:
    /// `ceil(approxBytes * 1.2)`.
    public nonisolated static func requiredFreeBytes(for approxBytes: Int64) -> Int64 {
        guard approxBytes > 0 else { return 0 }
        let scaled = approxBytes * 6
        return (scaled + 4) / 5
    }

    // MARK: - Queries

    public func installedRecords() -> [InstalledSpeechModel] {
        readIndex().installed
    }

    public func installed() -> [SpeechModelPack] {
        readIndex().installed.map(\.pack)
    }

    public func isInstalled(id: String) -> Bool {
        guard SpeechModelPack.isValidIdentifier(id) else { return false }
        return readIndex().installed.contains { $0.pack.id == id }
    }

    /// Re-hashes the installed model file and checks it still matches the pack
    /// recorded in `installed.json` and `pack.json`.
    public func verifyInstalled(id: String) -> Bool {
        guard SpeechModelPack.isValidIdentifier(id) else { return false }
        let index = readIndex()
        guard let entry = index.installed.first(where: { $0.pack.id == id }) else { return false }
        let fileManager = FileManager.default
        let directoryURL = packDirectory(for: id)
        let packURL = directoryURL.appendingPathComponent(Self.packFileName, isDirectory: false)
        let modelURL = directoryURL.appendingPathComponent(Self.modelFileName, isDirectory: false)
        guard fileManager.fileExists(atPath: packURL.path), fileManager.fileExists(atPath: modelURL.path) else { return false }
        guard let packData = try? Data(contentsOf: packURL),
              let storedPack = try? JSONDecoder().decode(SpeechModelPack.self, from: packData),
              storedPack == entry.pack
        else {
            return false
        }
        guard let hash = try? SpeechModelSha.sha256Hex(ofFileAt: modelURL) else { return false }
        return hash == entry.pack.normalizedSHA256
    }

    /// Sum of regular-file sizes under the base directory. Returns 0 when the
    /// directory does not exist yet.
    public func totalBytesOnDisk() -> Int64 {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { return 0 }
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    // MARK: - Install / uninstall

    /// Downloads, verifies and installs `pack`. The progress closure is invoked
    /// on the main actor with values in 0...1. On any failure the temporary
    /// directory is removed and no installed record is written.
    @discardableResult
    public func install(_ pack: SpeechModelPack, progress: @escaping (Double) -> Void) async throws -> URL {
        do {
            try pack.validate()
        } catch {
            throw SpeechModelError.invalidPack
        }

        let initialIndex = readIndex()
        guard !initialIndex.installed.contains(where: { $0.pack.id.lowercased() == pack.id.lowercased() }) else {
            throw SpeechModelError.alreadyInstalled
        }
        guard initialIndex.installed.count < Self.maximumInstalledModels else {
            throw SpeechModelError.invalidPack
        }

        let fileManager = FileManager.default
        let finalDirectory = packDirectory(for: pack.id)
        guard !fileManager.fileExists(atPath: finalDirectory.path) else {
            throw SpeechModelError.ioFailed
        }

        let requiredFree = Self.requiredFreeBytes(for: pack.approxBytes)
        guard freeSpaceProvider(directory) > requiredFree else {
            throw SpeechModelError.insufficientSpace
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw SpeechModelError.ioFailed
        }

        let temporaryDirectory = directory.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            throw SpeechModelError.ioFailed
        }
        // The temporary directory is removed on every exit path; after a
        // successful move `temporaryDirectory` no longer exists so this is a no-op.
        defer { try? fileManager.removeItem(at: temporaryDirectory) }

        let downloadedURL = temporaryDirectory.appendingPathComponent(Self.modelFileName, isDirectory: false)
        let relay = SpeechProgressRelay(progress)
        do {
            try await downloader.download(from: pack.downloadURL, to: downloadedURL, progress: { relay.report($0) })
        } catch let error as SpeechModelError {
            throw error
        } catch {
            throw SpeechModelError.downloadFailed
        }

        let downloadedSize: Int64
        do {
            let values = try downloadedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize else {
                throw SpeechModelError.downloadFailed
            }
            downloadedSize = Int64(size)
        } catch let error as SpeechModelError {
            throw error
        } catch {
            throw SpeechModelError.downloadFailed
        }
        guard downloadedSize <= SpeechModelPack.maxApproxBytes else {
            throw SpeechModelError.downloadFailed
        }

        let actualHash: String
        do {
            actualHash = try SpeechModelSha.sha256Hex(ofFileAt: downloadedURL)
        } catch {
            throw SpeechModelError.ioFailed
        }
        guard actualHash == pack.normalizedSHA256 else {
            throw SpeechModelError.checksumMismatch
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let packData = try encoder.encode(pack)
            try packData.write(to: temporaryDirectory.appendingPathComponent(Self.packFileName, isDirectory: false), options: .atomic)
        } catch {
            throw SpeechModelError.ioFailed
        }

        do {
            try fileManager.moveItem(at: temporaryDirectory, to: finalDirectory)
        } catch {
            throw SpeechModelError.ioFailed
        }

        var updatedIndex = readIndex()
        if updatedIndex.installed.contains(where: { $0.pack.id.lowercased() == pack.id.lowercased() }) {
            try? fileManager.removeItem(at: finalDirectory)
            throw SpeechModelError.alreadyInstalled
        }
        guard updatedIndex.installed.count < Self.maximumInstalledModels else {
            try? fileManager.removeItem(at: finalDirectory)
            throw SpeechModelError.invalidPack
        }
        updatedIndex.installed.append(InstalledSpeechModel(pack: pack, installedAt: clock()))
        do {
            try writeIndex(updatedIndex)
        } catch {
            try? fileManager.removeItem(at: finalDirectory)
            throw SpeechModelError.ioFailed
        }
        return finalDirectory
    }

    /// Removes the pack directory and its index entry. Throws `notInstalled`
    /// when the id is not recorded, or `invalidPack` for a malformed id.
    public func uninstall(id: String) throws {
        guard SpeechModelPack.isValidIdentifier(id) else { throw SpeechModelError.invalidPack }
        var index = readIndex()
        guard let position = index.installed.firstIndex(where: { $0.pack.id == id }) else {
            throw SpeechModelError.notInstalled
        }
        let entry = index.installed.remove(at: position)
        let directoryURL = packDirectory(for: entry.pack.id)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: directoryURL.path) {
            do {
                try fileManager.removeItem(at: directoryURL)
            } catch {
                throw SpeechModelError.ioFailed
            }
        }
        try writeIndex(index)
    }

    // MARK: - Private

    private var indexURL: URL {
        directory.appendingPathComponent(Self.indexFileName, isDirectory: false)
    }

    private func packDirectory(for id: String) -> URL {
        directory.appendingPathComponent(id, isDirectory: true)
    }

    private func readIndex() -> InstalledIndex {
        let empty = InstalledIndex(schemaVersion: SpeechModelManifest.currentSchemaVersion, installed: [])
        guard let data = try? Data(contentsOf: indexURL), data.count <= SpeechModelManifestLoader.maxManifestBytes else {
            return empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let index = try? decoder.decode(InstalledIndex.self, from: data),
              index.schemaVersion == SpeechModelManifest.currentSchemaVersion
        else {
            return empty
        }
        return index
    }

    private func writeIndex(_ index: InstalledIndex) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(index)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            throw SpeechModelError.ioFailed
        }
    }
}

/// Bridges downloader-thread progress callbacks back to the main actor so the
/// caller's non-Sendable closure is only ever invoked there.
private final class SpeechProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let handler: (Double) -> Void

    init(_ handler: @escaping (Double) -> Void) {
        self.handler = handler
    }

    func report(_ value: Double) {
        let clamped = value.isFinite ? min(max(value, 0), 1) : 0
        Task { @MainActor [self] in
            deliver(clamped)
        }
    }

    @MainActor
    private func deliver(_ value: Double) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler(value)
    }
}
