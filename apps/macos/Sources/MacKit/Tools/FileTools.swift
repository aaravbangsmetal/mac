import AppKit
import Foundation

/// Pure path sandboxing for the file tools. Every model-supplied path is
/// expanded, standardized and resolved against symlinks before it is compared
/// with the user-selected roots. Comparison is by path component, so
/// `/a/bc` is never inside `/a/b`.
public enum PathScope {
    public static func canonical(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let resolved = URL(fileURLWithPath: expanded)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard resolved.hasPrefix("/"), resolved.count > 1 else {
            return resolved == "/" ? "/" : nil
        }
        return resolved
    }

    public static func contains(path: String, scope: String) -> Bool {
        guard path.hasPrefix("/"), scope.hasPrefix("/") else { return false }
        if path == scope { return true }
        let prefix = scope.hasSuffix("/") ? scope : scope + "/"
        return path.hasPrefix(prefix)
    }

    public static func allows(path: String, scopes: [String]) -> Bool {
        scopes.contains { contains(path: path, scope: $0) }
    }

    /// Returns the canonical path when it is inside one of `scopes`.
    public static func allowedPath(_ raw: String, scopes: [String]) -> String? {
        guard let canonical = canonical(raw) else { return nil }
        return allows(path: canonical, scopes: scopes) ? canonical : nil
    }
}

/// User-selected file roots persisted in UserDefaults. A root is only ever
/// chosen through the native folder picker (or an injected chooser in tests);
/// the model supplies at most an initial suggestion for the picker.
public final class FileScopeStore: @unchecked Sendable {
    public static let defaultsKey = "mac.fileScopes"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var scopes: [String] {
        get {
            var seen = Set<String>()
            var result: [String] = []
            for raw in defaults.stringArray(forKey: Self.defaultsKey) ?? [] {
                guard let canonical = PathScope.canonical(raw) else { continue }
                guard canonical == "/" || canonical.count > 1 else { continue }
                guard seen.insert(canonical).inserted else { continue }
                result.append(canonical)
            }
            return result
        }
        set {
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in newValue {
                guard let canonical = PathScope.canonical(raw),
                      canonical == "/" || canonical.count > 1 else { continue }
                guard seen.insert(canonical).inserted else { continue }
                cleaned.append(canonical)
            }
            defaults.set(cleaned, forKey: Self.defaultsKey)
        }
    }

    @discardableResult
    public func add(_ raw: String) -> String? {
        guard let canonical = PathScope.canonical(raw) else { return nil }
        var list = scopes
        if !list.contains(canonical) {
            list.append(canonical)
            scopes = list
        }
        return canonical
    }

    @discardableResult
    public func remove(_ raw: String) -> Bool {
        guard let canonical = PathScope.canonical(raw) else { return false }
        let before = scopes
        let filtered = before.filter { $0 != canonical }
        guard filtered.count != before.count else { return false }
        scopes = filtered
        return true
    }

    public func clear() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// Returns the canonical path when it lies inside a selected root.
    public func allowedPath(_ raw: String) -> String? {
        PathScope.allowedPath(raw, scopes: scopes)
    }
}

/// Bounded text preview helpers for `file_read`. Reads are capped at 64 KB and
/// refuse binary data (NUL bytes or invalid UTF-8).
public enum FilePreview {
    public static let maxBytes = 64 * 1024
    public static let defaultLimit = maxBytes

    public static func clampOffset(_ value: Int?) -> Int {
        max(0, value ?? 0)
    }

    public static func clampLimit(_ value: Int?) -> Int {
        min(max(1, value ?? defaultLimit), maxBytes)
    }

    /// Decodes UTF-8 data, tolerating a multi-byte character cut by the chunk
    /// boundary at the very end. Returns nil for NUL bytes or invalid text.
    public static func decode(_ data: Data) -> String? {
        if data.isEmpty { return "" }
        if data.contains(0) { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        let maximumTrim = min(3, data.count - 1)
        guard maximumTrim > 0 else { return nil }
        for trim in 1...maximumTrim {
            let candidate = data.prefix(data.count - trim)
            if let text = String(data: candidate, encoding: .utf8) { return text }
        }
        return nil
    }
}

/// File tools with user-selected roots. They never generate shell commands:
/// listing, reading, opening, copying, moving and clipboard transfers use
/// Foundation and AppKit file APIs directly. Every path is validated against
/// the selected scopes first.
public enum FileTools {
    public static let maxListEntries = 100
    public static let maxCopySources = 20
    public static let maxClipboardPaths = 50

    // MARK: - file_scope_set

    /// Shows the native directory picker and stores the chosen root. `path` is
    /// only an initial directory suggestion; the user must confirm in the
    /// picker, so the model can never grant itself a scope.
    @MainActor
    public static func scopeSet(
        _ args: ToolArguments,
        scopes: FileScopeStore,
        chooser: (@MainActor (_ initial: String?) async -> String?)? = nil
    ) async -> ToolResult {
        do {
            var initial: String?
            if args.has("path") {
                guard let raw = args.string("path") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'path' must be a string.")
                }
                if let canonical = PathScope.canonical(raw) {
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
                       isDirectory.boolValue {
                        initial = canonical
                    }
                }
            }
            let chosen: String?
            if let chooser {
                chosen = await chooser(initial)
            } else {
                chosen = await presentDirectoryPicker(initial: initial)
            }
            guard let chosen else {
                return ToolResults.success(["selected": false, "scopes": scopes.scopes])
            }
            guard let canonical = PathScope.canonical(chosen) else {
                throw ToolFailure(ToolErrorCode.failed, "The chosen folder could not be used.")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ToolFailure(ToolErrorCode.failed, "The chosen item is not a folder.")
            }
            _ = scopes.add(canonical)
            return ToolResults.success([
                "selected": true,
                "path": canonical,
                "scopes": scopes.scopes,
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The folder could not be chosen.")
        }
    }

    @MainActor
    private static func presentDirectoryPicker(initial: String?) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a folder Mac may use for file requests."
        panel.directoryURL = initial.map { URL(fileURLWithPath: $0, isDirectory: true) }
        NSApp?.activate(ignoringOtherApps: true)
        return await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url?.path : nil)
            }
        }
    }

    // MARK: - file_list

    public static func list(_ args: ToolArguments, scopes: FileScopeStore) -> ToolResult {
        do {
            let rawPath = try args.requiredString("path")
            var limit = maxListEntries
            if args.has("limit") {
                guard let value = args.number("limit"), value.isFinite else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'limit' must be a number.")
                }
                limit = min(max(Int(value.rounded()), 1), maxListEntries)
            }
            guard let path = scopes.allowedPath(rawPath) else {
                throw ToolFailure(ToolErrorCode.pathNotAllowed, "That path is outside the selected file scopes.")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No folder exists at that path.")
            }
            let urls = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: path, isDirectory: true),
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: []
            )
            var entries: [(name: String, size: Int64, isDir: Bool)] = []
            for url in urls {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = values?.isDirectory ?? false
                let size = isDir ? 0 : Int64(values?.fileSize ?? 0)
                entries.append((name: url.lastPathComponent, size: size, isDir: isDir))
            }
            entries.sort { a, b in
                if a.isDir != b.isDir { return a.isDir && !b.isDir }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            let truncated = entries.count > limit
            let bounded = entries.prefix(limit).map { entry -> [String: Any] in
                [
                    "name": entry.name,
                    "size": entry.size,
                    "is_dir": entry.isDir,
                ]
            }
            return ToolResults.success([
                "path": path,
                "entries": bounded,
                "truncated": truncated,
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The folder could not be listed.")
        }
    }

    // MARK: - file_read

    public static func read(_ args: ToolArguments, scopes: FileScopeStore) -> ToolResult {
        do {
            let rawPath = try args.requiredString("path")
            var offset = 0
            if args.has("offset") {
                guard let value = args.number("offset"), value.isFinite else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'offset' must be a number.")
                }
                offset = FilePreview.clampOffset(Int(value.rounded()))
            }
            var limit = FilePreview.defaultLimit
            if args.has("limit") {
                guard let value = args.number("limit"), value.isFinite else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'limit' must be a number.")
                }
                limit = FilePreview.clampLimit(Int(value.rounded()))
            }
            guard let path = scopes.allowedPath(rawPath) else {
                throw ToolFailure(ToolErrorCode.pathNotAllowed, "That path is outside the selected file scopes.")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No file exists at that path.")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            let totalSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            if offset > 0 {
                try handle.seek(toOffset: UInt64(offset))
            }
            let data = try handle.read(upToCount: limit) ?? Data()
            guard let text = FilePreview.decode(data) else {
                throw ToolFailure(
                    ToolErrorCode.binaryFile,
                    "The file is binary or not UTF-8 text; it was not returned."
                )
            }
            let truncated = Int64(offset + data.count) < totalSize
            return ToolResults.success([
                "path": path,
                "text": text,
                "offset": offset,
                "bytes_read": data.count,
                "total_size": totalSize,
                "truncated": truncated,
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The file could not be read.")
        }
    }

    // MARK: - file_open

    /// Validates the argument for `file_open`: only local paths inside the
    /// selected scopes; URL strings (including http/https) are refused.
    public static func validateOpenPath(_ raw: String, scopes: FileScopeStore) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") {
            throw ToolFailure(
                ToolErrorCode.badArguments,
                "'path' must be a local file inside the selected scopes, not a URL."
            )
        }
        guard let path = scopes.allowedPath(trimmed) else {
            throw ToolFailure(ToolErrorCode.pathNotAllowed, "That path is outside the selected file scopes.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "No file exists at that path.")
        }
        return path
    }

    public static func open(_ args: ToolArguments, scopes: FileScopeStore) -> ToolResult {
        do {
            let raw = try args.requiredString("path")
            let path = try validateOpenPath(raw, scopes: scopes)
            guard NSWorkspace.shared.open(URL(fileURLWithPath: path)) else {
                throw ToolFailure(ToolErrorCode.failed, "The file could not be opened.")
            }
            return ToolResults.success(["opened": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The file could not be opened.")
        }
    }

    // MARK: - file_copy

    public static func copy(_ args: ToolArguments, scopes: FileScopeStore) async -> ToolResult {
        struct Plan: Sendable {
            let sources: [String]
            let destination: String
            let move: Bool
            let replace: Bool
        }
        do {
            guard args.has("sources") else {
                throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid 'sources'.")
            }
            guard let rawSources = args.raw["sources"] as? [Any], !rawSources.isEmpty else {
                throw ToolFailure(ToolErrorCode.badArguments, "'sources' must be a non-empty array of paths.")
            }
            guard rawSources.count <= maxCopySources else {
                throw ToolFailure(ToolErrorCode.badArguments, "'sources' has too many items.")
            }
            for item in rawSources {
                guard item is String else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'sources' must contain path strings.")
                }
            }
            let rawDestination = try args.requiredString("destination")
            let mode = try args.requiredString("mode").lowercased()
            guard mode == "copy" || mode == "move" else {
                throw ToolFailure(ToolErrorCode.badArguments, "'mode' must be copy or move.")
            }
            var replace = false
            if args.has("replace") {
                guard let value = args.bool("replace") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'replace' must be a boolean.")
                }
                replace = value
            }
            var sources: [String] = []
            for item in rawSources {
                guard let raw = item as? String else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'sources' must contain path strings.")
                }
                guard let path = scopes.allowedPath(raw) else {
                    throw ToolFailure(ToolErrorCode.pathNotAllowed, "A source path is outside the selected file scopes.")
                }
                guard FileManager.default.fileExists(atPath: path) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "A source no longer exists.")
                }
                sources.append(path)
            }
            guard let destination = scopes.allowedPath(rawDestination) else {
                throw ToolFailure(ToolErrorCode.pathNotAllowed, "The destination is outside the selected file scopes.")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: destination, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "The destination folder does not exist.")
            }
            let plan = Plan(sources: sources, destination: destination, move: mode == "move", replace: replace)

            // Preflight every destination so a collision never leaves a
            // half-finished batch and overwrite is refused unless replace=true.
            var moves: [(source: String, target: String)] = []
            var seenTargets = Set<String>()
            for source in plan.sources {
                let name = URL(fileURLWithPath: source).lastPathComponent
                guard !name.isEmpty else {
                    throw ToolFailure(ToolErrorCode.badArguments, "A source has no file name.")
                }
                let target = URL(fileURLWithPath: destination, isDirectory: true)
                    .appendingPathComponent(name)
                    .standardizedFileURL
                    .path
                guard PathScope.contains(path: target, scope: destination) else {
                    throw ToolFailure(ToolErrorCode.pathNotAllowed, "A destination item leaves the selected folder.")
                }
                guard seenTargets.insert(target).inserted else {
                    throw ToolFailure(ToolErrorCode.badArguments, "Two sources have the same file name.")
                }
                if FileManager.default.fileExists(atPath: target) {
                    guard plan.replace else {
                        throw ToolFailure(
                            ToolErrorCode.fileExists,
                            "An item already exists at the destination; set replace true to overwrite it."
                        )
                    }
                    guard target != source else {
                        throw ToolFailure(ToolErrorCode.badArguments, "A source and destination are the same item.")
                    }
                }
                moves.append((source: source, target: target))
            }

            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<[String], ToolFailure> in
                let manager = FileManager.default
                var names: [String] = []
                for item in moves {
                    let targetURL = URL(fileURLWithPath: item.target)
                    if manager.fileExists(atPath: item.target) {
                        do {
                            try manager.removeItem(at: targetURL)
                        } catch {
                            return .failure(ToolFailure(ToolErrorCode.failed, "An existing destination item could not be replaced."))
                        }
                    }
                    do {
                        if plan.move {
                            try manager.moveItem(atPath: item.source, toPath: item.target)
                        } else {
                            try manager.copyItem(atPath: item.source, toPath: item.target)
                        }
                    } catch {
                        return .failure(ToolFailure(ToolErrorCode.failed, "A file could not be copied or moved."))
                    }
                    // Verify at the destination before reporting success.
                    guard manager.fileExists(atPath: item.target) else {
                        return .failure(ToolFailure(ToolErrorCode.failed, "The copied item was not found at the destination."))
                    }
                    if plan.move, manager.fileExists(atPath: item.source) {
                        return .failure(ToolFailure(ToolErrorCode.failed, "The moved source is still present."))
                    }
                    names.append(targetURL.lastPathComponent)
                }
                return .success(names)
            }.value

            switch outcome {
            case .success(let names):
                return ToolResults.success([
                    "mode": mode,
                    "count": names.count,
                    "verified": true,
                ])
            case .failure(let failure):
                return ToolResults.failure(failure.code, failure.message)
            }
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The files could not be copied or moved.")
        }
    }

    // MARK: - file_clipboard_set

    public static func clipboardSet(_ args: ToolArguments, scopes: FileScopeStore) -> ToolResult {
        do {
            guard let rawPaths = args.raw["paths"] as? [Any], !rawPaths.isEmpty else {
                throw ToolFailure(ToolErrorCode.badArguments, "'paths' must be a non-empty array of paths.")
            }
            guard rawPaths.count <= maxClipboardPaths else {
                throw ToolFailure(ToolErrorCode.badArguments, "'paths' has too many items.")
            }
            var urls: [NSURL] = []
            for item in rawPaths {
                guard let raw = item as? String else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'paths' must contain path strings.")
                }
                guard let path = scopes.allowedPath(raw) else {
                    throw ToolFailure(ToolErrorCode.pathNotAllowed, "A path is outside the selected file scopes.")
                }
                guard FileManager.default.fileExists(atPath: path) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "A path no longer exists.")
                }
                urls.append(URL(fileURLWithPath: path) as NSURL)
            }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let written = pasteboard.writeObjects(urls)
            guard written else {
                throw ToolFailure(ToolErrorCode.failed, "The files could not be placed on the clipboard.")
            }
            return ToolResults.success(["set": true, "count": urls.count])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The files could not be placed on the clipboard.")
        }
    }
}
