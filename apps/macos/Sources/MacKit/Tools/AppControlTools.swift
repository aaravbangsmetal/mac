import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// One discovered application: installed on disk, currently running, or both.
public struct DiscoveredApp: Equatable, Sendable {
    public let name: String
    public let path: String
    public let bundleID: String?
    public let running: Bool

    public init(name: String, path: String, bundleID: String?, running: Bool) {
        self.name = name
        self.path = path
        self.bundleID = bundleID
        self.running = running
    }
}

/// Pure merging and ordering for installed and running app lists.
public enum AppDiscovery {
    public static let maxApps = 400

    public static func merge(
        installed: [DiscoveredApp],
        running: [DiscoveredApp],
        limit: Int = maxApps
    ) -> [DiscoveredApp] {
        var byBundle: [String: Int] = [:]
        var byPath: [String: Int] = [:]
        var byName: [String: Int] = [:]
        var result: [DiscoveredApp] = []

        func indexKeys(for app: DiscoveredApp) -> (bundle: String?, path: String?, name: String) {
            (
                bundle: app.bundleID?.lowercased(),
                path: app.path.isEmpty ? nil : app.path.lowercased(),
                name: app.name.lowercased()
            )
        }

        for app in installed {
            guard result.count < limit else { break }
            let keys = indexKeys(for: app)
            if let bundle = keys.bundle, byBundle[bundle] != nil { continue }
            if let path = keys.path, !path.isEmpty, byPath[path] != nil { continue }
            let index = result.count
            result.append(app)
            if let bundle = keys.bundle, !bundle.isEmpty { byBundle[bundle] = index }
            if let path = keys.path, !path.isEmpty { byPath[path] = index }
            if byName[keys.name] == nil { byName[keys.name] = index }
        }

        for app in running {
            let keys = indexKeys(for: app)
            if let bundle = keys.bundle, let index = byBundle[bundle] {
                result[index] = DiscoveredApp(
                    name: result[index].name,
                    path: result[index].path,
                    bundleID: result[index].bundleID ?? app.bundleID,
                    running: true
                )
                continue
            }
            if let path = keys.path, let index = byPath[path] {
                result[index] = DiscoveredApp(
                    name: result[index].name,
                    path: result[index].path,
                    bundleID: result[index].bundleID ?? app.bundleID,
                    running: true
                )
                continue
            }
            if let index = byName[keys.name], result[index].running == false,
               result[index].bundleID == nil || app.bundleID == nil || result[index].bundleID == app.bundleID {
                result[index] = DiscoveredApp(
                    name: result[index].name,
                    path: result[index].path,
                    bundleID: result[index].bundleID ?? app.bundleID,
                    running: true
                )
                continue
            }
            guard result.count < limit else { continue }
            let index = result.count
            result.append(app)
            if let bundle = keys.bundle, !bundle.isEmpty { byBundle[bundle] = index }
            if let path = keys.path, !path.isEmpty { byPath[path] = index }
            if byName[keys.name] == nil { byName[keys.name] = index }
        }

        return result.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.path < $1.path
        }
    }
}

/// Pure classification of a window as a pending dialog (sheet or dialog
/// window). Apps use this to report `needs_user_input` instead of forcing a
/// close over unsaved changes.
public enum PendingDialogClassifier {
    public static func isDialog(role: String, subrole: String?) -> Bool {
        if role == "AXSheet" || role == "AXDialog" { return true }
        if let subrole, subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXSheet" {
            return true
        }
        return false
    }
}

/// `app_list`, `app_close`, `window_close` and `window_restore`.
@MainActor
public enum AppControlTools {
    // MARK: - app_list

    public static func listApps() -> ToolResult {
        var installed: [DiscoveredApp] = []
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        let roots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            home.appendingPathComponent("Applications", isDirectory: true),
        ]
        var seenPaths = Set<String>()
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
        for directory in searchDirectories {
            guard installed.count < AppDiscovery.maxApps else { break }
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                guard installed.count < AppDiscovery.maxApps else { break }
                let canonical = PathScope.canonical(entry.path) ?? entry.path
                guard seenPaths.insert(canonical).inserted else { continue }
                let bundle = Bundle(url: entry)
                let rawName = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                    ?? (bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
                    ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
                    ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
                    ?? entry.deletingPathExtension().lastPathComponent
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let bundleID = bundle?.bundleIdentifier
                installed.append(DiscoveredApp(
                    name: name,
                    path: entry.path,
                    bundleID: bundleID,
                    running: false
                ))
            }
        }

        let ownPID = getpid()
        var running: [DiscoveredApp] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier > 0, app.processIdentifier != ownPID,
                  !app.isTerminated, app.activationPolicy != .prohibited else { continue }
            let name = AppResolver.displayName(of: app)
            let path = app.bundleURL?.path ?? ""
            running.append(DiscoveredApp(
                name: name,
                path: path,
                bundleID: app.bundleIdentifier,
                running: true
            ))
        }

        let merged = AppDiscovery.merge(installed: installed, running: running)
        let payload: [[String: Any]] = merged.map { app in
            var item: [String: Any] = [
                "name": app.name,
                "path": app.path,
                "running": app.running,
            ]
            if let bundleID = app.bundleID, !bundleID.isEmpty {
                item["bundle_id"] = bundleID
            }
            return item
        }
        return ToolResults.success(["apps": payload])
    }

    // MARK: - app_close

    public static func closeApp(_ args: ToolArguments) async -> ToolResult {
        do {
            let name = try args.requiredString("name")
            guard let app = AppResolver.runningApp(named: name) else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No running app matches that name.")
            }
            if app.processIdentifier == getpid() {
                throw ToolFailure(ToolErrorCode.unsupported, "Mac does not close itself.")
            }
            let displayName = AppResolver.displayName(of: app)
            guard app.terminate() else {
                throw ToolFailure(ToolErrorCode.failed, "The app could not be asked to close.")
            }
            var waited = 0
            while waited < 1_600 {
                if app.isTerminated {
                    return ToolResults.success(
                        ["closed": true, "app": displayName],
                        effect: .verified(.window)
                    )
                }
                if Task.isCancelled {
                    throw ToolFailure(ToolErrorCode.cancelled, "Closing the app was cancelled.")
                }
                if pendingDialog(pid: app.processIdentifier) {
                    return ToolResults.failure(
                        ToolErrorCode.needsUserInput,
                        "The app is waiting for your input before it closes.",
                        extra: ["closed": false, "needs_user_input": true, "app": displayName],
                        effect: .unknown(.window)
                    )
                }
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    throw ToolFailure(ToolErrorCode.cancelled, "Closing the app was cancelled.")
                }
                waited += 100
            }
            if app.isTerminated {
                return ToolResults.success(
                    ["closed": true, "app": displayName],
                    effect: .verified(.window)
                )
            }
            return ToolResults.success(
                ["closed": false, "app": displayName],
                effect: .contradicted(.window)
            )
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The app could not be closed.")
        }
    }

    // MARK: - window_close

    public static func closeWindow(_ args: ToolArguments) async -> ToolResult {
        do {
            let appQuery = try args.optionalString("app")
            let titleQuery = try args.optionalString("title")
            try WindowTools.requireAccessibility()
            let target = try AXWindowResolver.resolve(app: appQuery, title: titleQuery)
            if target.pid == getpid() {
                throw ToolFailure(ToolErrorCode.unsupported, "Mac does not close its own windows.")
            }
            guard let closeButton = AX.elementAttribute(target.window, AX.closeButtonAttr) else {
                throw ToolFailure(ToolErrorCode.unsupported, "The window has no close button.")
            }
            guard AX.perform(AX.pressAction, on: closeButton) else {
                throw ToolFailure(ToolErrorCode.failed, "The window did not accept a close request.")
            }
            let window = target.window
            let appElement = target.appElement
            var waited = 0
            while waited < 500 {
                do {
                    try await Task.sleep(for: .milliseconds(60))
                } catch {
                    throw ToolFailure(ToolErrorCode.cancelled, "Closing the window was cancelled.")
                }
                waited += 60
                if !windowExists(window, in: appElement) {
                    return ToolResults.success(
                        ["closed": true, "app": target.appName, "title": target.windowTitle],
                        effect: .verified(.window)
                    )
                }
                if pendingDialog(pid: target.pid) || windowContainsSheet(window) {
                    return ToolResults.failure(
                        ToolErrorCode.needsUserInput,
                        "The window is waiting for your input before it closes.",
                        extra: [
                            "closed": false,
                            "needs_user_input": true,
                            "app": target.appName,
                        ],
                        effect: .unknown(.window)
                    )
                }
            }
            return ToolResults.success(
                ["closed": false, "app": target.appName, "title": target.windowTitle],
                effect: .contradicted(.window)
            )
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The window could not be closed.")
        }
    }

    // MARK: - window_restore

    public static func restoreWindow(_ args: ToolArguments) async -> ToolResult {
        do {
            let appQuery = try args.optionalString("app")
            let titleQuery = try args.optionalString("title")
            try WindowTools.requireAccessibility()
            let target = try AXWindowResolver.resolve(app: appQuery, title: titleQuery)
            let wasMinimized = AX.boolAttribute(target.window, AX.minimizedAttr) ?? false
            if wasMinimized {
                _ = AX.setBool(target.window, AX.minimizedAttr, false)
            }
            _ = AX.setBool(target.window, AX.mainAttr, true)
            _ = AX.perform(AX.raiseAction, on: target.window)
            _ = AX.setElement(target.appElement, AX.focusedWindowAttr, target.window)
            _ = AppResolver.requestActivate(target.app)
            let frontmost = await AppResolver.pollFrontmost(pid: target.pid, timeout: 0.8)
            let stillMinimized = AX.boolAttribute(target.window, AX.minimizedAttr) ?? false
            let restored = !stillMinimized
            let effect: EffectEvidence
            if wasMinimized {
                effect = restored ? .verified(.window) : .contradicted(.window)
            } else {
                effect = restored ? .verified(.window) : .unknown(.window)
            }
            return ToolResults.success([
                "restored": restored,
                "minimized": stillMinimized,
                "frontmost": frontmost,
                "app": target.appName,
                "title": target.windowTitle,
            ], effect: effect)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The window could not be restored.")
        }
    }

    // MARK: - Dialog detection

    static func pendingDialog(pid: pid_t) -> Bool {
        guard AX.isTrusted, pid > 0, pid != getpid() else { return false }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)
        for window in AX.windows(of: appElement).prefix(8) {
            AXUIElementSetMessagingTimeout(window, 0.15)
            let role = AX.stringAttribute(window, AX.roleAttr) ?? ""
            let subrole = AX.stringAttribute(window, AX.subroleAttr)
            if PendingDialogClassifier.isDialog(role: role, subrole: subrole) {
                return true
            }
            // A sheet is often exposed as a child of its parent window.
            for child in AX.children(of: window).prefix(24) {
                let childRole = AX.stringAttribute(child, AX.roleAttr) ?? ""
                let childSubrole = AX.stringAttribute(child, AX.subroleAttr)
                if PendingDialogClassifier.isDialog(role: childRole, subrole: childSubrole) {
                    return true
                }
            }
        }
        return false
    }

    private static func windowContainsSheet(_ window: AXUIElement) -> Bool {
        for child in AX.children(of: window).prefix(24) {
            let role = AX.stringAttribute(child, AX.roleAttr) ?? ""
            let subrole = AX.stringAttribute(child, AX.subroleAttr)
            if PendingDialogClassifier.isDialog(role: role, subrole: subrole) {
                return true
            }
        }
        return false
    }

    private static func windowExists(_ window: AXUIElement, in appElement: AXUIElement) -> Bool {
        AX.windows(of: appElement).contains { CFEqual($0, window) }
    }
}
