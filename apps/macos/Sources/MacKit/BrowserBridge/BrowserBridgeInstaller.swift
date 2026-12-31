import Foundation

public enum BrowserBridgeInstallerError: Error, Equatable, LocalizedError, Sendable {
    case invalidExtensionID
    case invalidExecutable
    case noHostDirectories
    case invalidDestination

    public var errorDescription: String? {
        switch self {
        case .invalidExtensionID:
            return "The extension ID must be 32 lowercase characters from a to p."
        case .invalidExecutable:
            return "The host executable must be an existing executable file."
        case .noHostDirectories:
            return "No existing NativeMessagingHosts folder was found."
        case .invalidDestination:
            return "Refusing to write outside a discovered native messaging host folder."
        }
    }
}

/// Installs and removes the native messaging host manifest for Chromium-based
/// browsers.
///
/// Browser names are not hardcoded: existing `NativeMessagingHosts` folders
/// are discovered by walking two levels below `~/Library/Application Support`.
public enum BrowserBridgeInstaller {
    public static let hostName = "io.github.aaravbangsmetal.mac.bridge"
    public static let manifestFileName = "io.github.aaravbangsmetal.mac.bridge.json"
    public static let extensionIDLength = 32
    private static let hostDirectoryName = "NativeMessagingHosts"

    /// A Chrome extension ID is 32 characters from a to p.
    public static func validateExtensionID(_ id: String) -> Bool {
        guard id.unicodeScalars.count == extensionIDLength else {
            return false
        }
        return id.unicodeScalars.allSatisfy { $0.value >= 97 && $0.value <= 112 }
    }

    public static func allowedOrigins(for extensionID: String) throws -> [String] {
        guard validateExtensionID(extensionID) else {
            throw BrowserBridgeInstallerError.invalidExtensionID
        }
        return ["chrome-extension://\(extensionID)/"]
    }

    /// Existing `NativeMessagingHosts` directories found under `base`
    /// (`~/Library/Application Support` when `base` is nil), sorted by path.
    public static func hostDirectories(base: URL? = nil) -> [URL] {
        let root = standardizedBase(base)
        var found: [URL] = []
        var seen = Set<String>()

        func consider(_ candidate: URL) {
            let standardized = candidate.standardizedFileURL
            guard standardized.lastPathComponent == hostDirectoryName else {
                return
            }
            let fm = FileManager.default
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: standardized.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return
            }
            guard let values = try? standardized.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  values.isSymbolicLink != true else {
                return
            }
            guard isContained(standardized, in: root) else {
                return
            }
            if seen.insert(standardized.path).inserted {
                found.append(standardized)
            }
        }

        for first in subdirectories(of: root) {
            consider(first.appendingPathComponent(hostDirectoryName, isDirectory: true))
            for second in subdirectories(of: first) {
                consider(second.appendingPathComponent(hostDirectoryName, isDirectory: true))
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Manifest files currently present in discovered host directories.
    public static func installedManifests(base: URL? = nil) -> [URL] {
        let fm = FileManager.default
        return hostDirectories(base: base).map {
            $0.appendingPathComponent(manifestFileName, isDirectory: false)
        }.filter { url in
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    }

    /// The manifest contents without writing anything.
    public static func manifestObject(extensionID: String, executable: URL) throws -> [String: Any] {
        let origins = try allowedOrigins(for: extensionID)
        let executableURL = try validatedExecutable(executable)
        return [
            "name": hostName,
            "description": "Mac Browser Bridge native messaging host",
            "path": executableURL.path,
            "type": "stdio",
            "allowed_origins": origins,
        ]
    }

    /// Writes the host manifest into every discovered host directory.
    ///
    /// Validates the extension ID, the executable path and every destination
    /// before writing; only existing `NativeMessagingHosts` folders inside the
    /// base directory are ever touched.
    public static func install(extensionID: String, executable: URL, base: URL? = nil) throws {
        guard validateExtensionID(extensionID) else {
            throw BrowserBridgeInstallerError.invalidExtensionID
        }
        let manifest = try manifestObject(extensionID: extensionID, executable: executable)
        let directories = hostDirectories(base: base)
        guard !directories.isEmpty else {
            throw BrowserBridgeInstallerError.noHostDirectories
        }
        let root = standardizedBase(base)
        for directory in directories {
            guard directory.lastPathComponent == hostDirectoryName, isContained(directory, in: root) else {
                throw BrowserBridgeInstallerError.invalidDestination
            }
        }

        var data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)

        for directory in directories {
            guard directory.lastPathComponent == hostDirectoryName,
                  isContained(directory, in: root),
                  (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else {
                throw BrowserBridgeInstallerError.invalidDestination
            }
            let destination = directory.appendingPathComponent(manifestFileName, isDirectory: false)
            guard destination.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else {
                throw BrowserBridgeInstallerError.invalidDestination
            }
            try data.write(to: destination, options: .atomic)
        }
    }

    /// Removes installed manifests from discovered host directories.
    public static func uninstall(base: URL? = nil) {
        let fm = FileManager.default
        for manifest in installedManifests(base: base) {
            try? fm.removeItem(at: manifest)
        }
    }

    private static func applicationSupportBase() -> URL {
        if let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return url
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    private static func standardizedBase(_ base: URL?) -> URL {
        (base ?? applicationSupportBase()).standardizedFileURL
    }

    private static func validatedExecutable(_ executable: URL) throws -> URL {
        guard executable.isFileURL else {
            throw BrowserBridgeInstallerError.invalidExecutable
        }
        let path = executable.standardizedFileURL.path
        guard path.hasPrefix("/"),
              !path.contains("\n"),
              !path.contains("\r"),
              !path.contains("\0") else {
            throw BrowserBridgeInstallerError.invalidExecutable
        }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fm.isExecutableFile(atPath: path) else {
            throw BrowserBridgeInstallerError.invalidExecutable
        }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    private static func isContained(_ url: URL, in root: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        if path == rootPath {
            return true
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    private static func subdirectories(of directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries.compactMap { entry in
            guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                return nil
            }
            return entry.standardizedFileURL
        }.sorted { $0.path < $1.path }
    }
}
