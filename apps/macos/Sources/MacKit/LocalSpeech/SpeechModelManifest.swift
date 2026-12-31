import Foundation

/// A downloadable speech model or voice pack described by a manifest.
///
/// The manifest is the only place model ids, names, sizes and URLs come from:
/// nothing in the code hardcodes a catalog. Every property is validated before
/// the installer will touch the network or the disk.
public struct SpeechModelPack: Codable, Equatable, Identifiable, Sendable {
    /// Upper bound for a single pack (8 GiB) so a typo cannot ask for a whole disk.
    public static let maxApproxBytes: Int64 = 8 * 1024 * 1024 * 1024
    /// Ids are used as directory names, so they stay short and filesystem-safe.
    public static let maxIdentifierLength = 64

    public var id: String
    public var name: String
    public var version: String
    public var language: String?
    public var approxBytes: Int64
    public var sha256: String
    public var downloadURL: URL
    public var license: String?

    public init(
        id: String,
        name: String,
        version: String,
        language: String? = nil,
        approxBytes: Int64,
        sha256: String,
        downloadURL: URL,
        license: String? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.language = language
        self.approxBytes = approxBytes
        self.sha256 = sha256
        self.downloadURL = downloadURL
        self.license = license
    }

    /// Letters, digits, `-` and `_` only, non-empty and bounded in length.
    /// No dots, slashes or separators, so an id can never traverse paths.
    public static func isValidIdentifier(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxIdentifierLength else { return false }
        for scalar in id.unicodeScalars {
            switch scalar.value {
            case 48...57, 65...90, 97...122, 45, 95:
                continue
            default:
                return false
            }
        }
        return true
    }

    /// Exactly 64 hexadecimal characters (either case).
    public static func isValidSHA256(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 64 else { return false }
        for byte in bytes {
            switch byte {
            case 48...57, 65...70, 97...102:
                continue
            default:
                return false
            }
        }
        return true
    }

    /// HTTPS URL with a non-empty host. Loopback HTTP is not allowed here.
    public static func isValidDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        guard let host = url.host, !host.isEmpty else { return false }
        return true
    }

    /// Lowercased digest for comparison with the streaming hash of the download.
    public var normalizedSHA256: String {
        sha256.lowercased()
    }

    /// Throws `SpeechModelError.invalidPack` on the first violated constraint.
    public func validate() throws {
        guard Self.isValidIdentifier(id) else { throw SpeechModelError.invalidPack }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SpeechModelError.invalidPack }
        guard !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SpeechModelError.invalidPack }
        guard Self.isValidSHA256(sha256) else { throw SpeechModelError.invalidPack }
        guard approxBytes >= 0, approxBytes <= Self.maxApproxBytes else { throw SpeechModelError.invalidPack }
        guard Self.isValidDownloadURL(downloadURL) else { throw SpeechModelError.invalidPack }
    }
}

/// The JSON document a manifest file or URL contains.
public struct SpeechModelManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maxModels = 50

    public var schemaVersion: Int
    public var models: [SpeechModelPack]

    public init(schemaVersion: Int = SpeechModelManifest.currentSchemaVersion, models: [SpeechModelPack]) {
        self.schemaVersion = schemaVersion
        self.models = models
    }

    /// Checks the schema version, the model cap, every pack, and duplicate ids.
    /// Duplicate detection is case-insensitive because the default macOS volume is.
    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else { throw SpeechModelError.invalidPack }
        guard models.count <= Self.maxModels else { throw SpeechModelError.invalidPack }
        var seen = Set<String>()
        for model in models {
            try model.validate()
            guard seen.insert(model.id.lowercased()).inserted else { throw SpeechModelError.invalidPack }
        }
    }
}

/// Loads and validates manifests from data, a local file, or an HTTPS URL.
public enum SpeechModelManifestLoader {
    /// A manifest is tiny; anything larger is rejected before decoding.
    public static let maxManifestBytes = 2 * 1024 * 1024
    public static let requestTimeout: TimeInterval = 60

    public static func parse(_ data: Data) throws -> SpeechModelManifest {
        guard !data.isEmpty, data.count <= maxManifestBytes else { throw SpeechModelError.invalidPack }
        let manifest: SpeechModelManifest
        do {
            manifest = try JSONDecoder().decode(SpeechModelManifest.self, from: data)
        } catch {
            throw SpeechModelError.invalidPack
        }
        do {
            try manifest.validate()
        } catch {
            throw SpeechModelError.invalidPack
        }
        return manifest
    }

    /// Reads a local `file://` manifest or fetches an `https://` one.
    /// Network failures map to `SpeechModelError.downloadFailed`; malformed
    /// content maps to `SpeechModelError.invalidPack`.
    public static func load(from url: URL) async throws -> SpeechModelManifest {
        if url.isFileURL {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw SpeechModelError.invalidPack
            }
            return try parse(data)
        }

        guard SpeechModelPack.isValidDownloadURL(url) else { throw SpeechModelError.invalidPack }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout * 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SpeechModelError.downloadFailed
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SpeechModelError.downloadFailed
        }
        guard data.count <= maxManifestBytes else { throw SpeechModelError.invalidPack }
        return try parse(data)
    }
}
