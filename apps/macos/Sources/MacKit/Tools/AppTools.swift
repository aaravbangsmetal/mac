import AppKit
import CoreGraphics
import Foundation

/// Finds running apps by name or bundle id, locates installed apps in the
/// standard application folders, and activates or launches them.
@MainActor
public enum AppResolver {
    public static func normalizeAppName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".app") {
            name = String(name.dropLast(4))
        }
        return name
    }

    public static func displayName(of app: NSRunningApplication) -> String {
        if let name = app.localizedName, !name.isEmpty { return name }
        if let bundle = app.bundleIdentifier, !bundle.isEmpty { return bundle }
        return "Unknown"
    }

    /// Matches running apps by bundle id (exact), localized name (exact),
    /// bundle id tail, prefix, then substring. Mac's own process is excluded.
    public static func runningApp(named query: String) -> NSRunningApplication? {
        let wanted = normalizeAppName(query)
        guard !wanted.isEmpty else { return nil }
        let ownPID = getpid()
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            app.processIdentifier != ownPID
                && !app.isTerminated
                && app.activationPolicy != .prohibited
                && app.processIdentifier > 0
        }
        var bestApp: NSRunningApplication?
        var bestScore = 0
        for app in apps {
            let name = normalizeAppName(app.localizedName ?? "")
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            let bundleTail = bundle.split(separator: ".").last.map(String.init) ?? ""
            var score = 0
            if !bundle.isEmpty && bundle == wanted {
                score = 100
            } else if !name.isEmpty && name == wanted {
                score = 90
            } else if !bundleTail.isEmpty && bundleTail == wanted {
                score = 80
            } else if (!name.isEmpty && name.hasPrefix(wanted)) || (!bundleTail.isEmpty && bundleTail.hasPrefix(wanted)) {
                score = 60
            } else if (!name.isEmpty && name.contains(wanted)) || (!bundle.isEmpty && bundle.contains(wanted)) {
                score = 40
            }
            if score > bestScore {
                bestScore = score
                bestApp = app
            }
        }
        return bestApp
    }

    /// The frontmost app that is not Mac itself. When Mac's panel is key,
    /// falls back to the frontmost on-screen window owner, then to any
    /// visible regular app.
    public static func frontmostOtherApp() -> NSRunningApplication? {
        let ownPID = getpid()
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ownPID,
           front.processIdentifier > 0 {
            return front
        }
        if let ownerPID = WindowTools.frontmostWindowOwnerPID(excluding: ownPID),
           let owner = NSRunningApplication(processIdentifier: ownerPID),
           owner.processIdentifier != ownPID {
            return owner
        }
        return NSWorkspace.shared.runningApplications.first { app in
            app.processIdentifier != ownPID
                && app.processIdentifier > 0
                && app.activationPolicy == .regular
                && !app.isHidden
                && !app.isTerminated
        }
    }

    /// Locates an installed application bundle by name in /Applications,
    /// /System/Applications, ~/Applications and their immediate subfolders.
    public static func appURL(named query: String) -> URL? {
        let displayName = normalizeAppName(query)
        guard !displayName.isEmpty else { return nil }
        if query.contains("."), !query.lowercased().hasSuffix(".app"),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return url
        }

        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        let roots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            home.appendingPathComponent("Applications", isDirectory: true),
        ]

        var searchDirectories: [URL] = []
        for root in roots {
            searchDirectories.append(root)
            guard let entries = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries {
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory && entry.pathExtension.lowercased() != "app" {
                    searchDirectories.append(entry)
                }
            }
        }

        let directName: String? = {
            guard !query.contains("/"), !query.isEmpty else { return nil }
            return query.lowercased().hasSuffix(".app") ? query : "\(query).app"
        }()

        var containsMatch: URL?
        for directory in searchDirectories {
            if let directName {
                let direct = directory.appendingPathComponent(directName)
                if fileManager.fileExists(atPath: direct.path) {
                    return direct
                }
            }
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                let candidate = normalizeAppName(entry.lastPathComponent)
                if candidate == displayName { return entry }
                if containsMatch == nil && candidate.contains(displayName) {
                    containsMatch = entry
                }
            }
        }
        return containsMatch
    }

    /// Asks the system to bring an app forward. The activate-all-windows and
    /// ignore-other-apps flags are OR-ed by raw value because the second flag
    /// is deprecated as a symbol but still honored on older systems.
    @discardableResult
    public static func requestActivate(_ app: NSRunningApplication) -> Bool {
        _ = app.unhide()
        let raw = NSApplication.ActivationOptions.activateAllWindows.rawValue | (1 << 1)
        return app.activate(options: NSApplication.ActivationOptions(rawValue: raw))
    }

    public static func pollFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while true {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            if Date() >= deadline { break }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                break
            }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// Activates a running app and polls briefly for it to become frontmost.
    public static func activate(_ app: NSRunningApplication, timeout: TimeInterval = 1.5) async -> Bool {
        _ = requestActivate(app)
        return await pollFrontmost(pid: app.processIdentifier, timeout: timeout)
    }

    public static func launchApp(at url: URL) async -> Result<NSRunningApplication, ToolFailure> {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
                if let app {
                    continuation.resume(returning: .success(app))
                } else if error != nil {
                    continuation.resume(returning: .failure(ToolFailure(ToolErrorCode.failed, "The app could not be opened.")))
                } else {
                    continuation.resume(returning: .failure(ToolFailure(ToolErrorCode.failed, "The app did not start.")))
                }
            }
        }
    }
}

@MainActor
public enum AppTools {
    public static func open(_ args: ToolArguments) async -> ToolResult {
        do {
            let name = try args.requiredString("name")
            if let running = AppResolver.runningApp(named: name) {
                let frontmost = await AppResolver.activate(running)
                return ToolResults.success([
                    "app": AppResolver.displayName(of: running),
                    "frontmost": frontmost,
                ])
            }
            guard let url = AppResolver.appURL(named: name) else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No application with that name was found.")
            }
            let launched: NSRunningApplication
            switch await AppResolver.launchApp(at: url) {
            case .success(let app):
                launched = app
            case .failure(let failure):
                throw failure
            }
            let frontmost = await AppResolver.pollFrontmost(pid: launched.processIdentifier, timeout: 1.5)
            return ToolResults.success([
                "app": AppResolver.displayName(of: launched),
                "frontmost": frontmost,
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The app could not be opened.")
        }
    }

    /// Opens an http or https link in the user's preferred discovered browser,
    /// or the system default when no usable preference is set. The argument is
    /// validated before any handler is consulted or launched.
    public static func openURL(_ args: ToolArguments, store: SettingsStore = .shared) async -> ToolResult {
        do {
            let raw = try args.requiredString("url")
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host,
                  !host.isEmpty else {
                throw ToolFailure(ToolErrorCode.badArguments, "'url' must be an http or https URL.")
            }
            let preferred = BrowserCatalog.normalize(store.preferredBrowser)
            let handlers = preferred.isEmpty ? [] : BrowserCatalog.available()
            let opened = await BrowserOpen.open(
                url: url,
                preferredIdentifier: preferred,
                handlers: handlers
            )
            guard opened else {
                throw ToolFailure(ToolErrorCode.failed, "The URL could not be opened.")
            }
            return ToolResults.success(["opened": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for open_url.")
        }
    }
}
