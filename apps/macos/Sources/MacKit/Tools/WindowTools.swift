import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Window listing, focusing and arrangement in global top-left points.
@MainActor
public enum WindowTools {
    public static let maxListedWindows = 40

    // MARK: - window_list

    public static func list() -> ToolResult {
        let ownPID = getpid()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return ToolResults.success(["windows": [[String: Any]]()])
        }
        var windows: [[String: Any]] = []
        for info in raw {
            guard windows.count < maxListedWindows else { break }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard ownerPID > 0, ownerPID != ownPID else { continue }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard !owner.isEmpty else { continue }
            let windowNumber = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            guard windowNumber > 0 else { continue }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            guard let boundsDictionary = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) else { continue }
            guard bounds.width >= 8, bounds.height >= 8,
                  bounds.origin.x.isFinite, bounds.origin.y.isFinite,
                  bounds.width.isFinite, bounds.height.isFinite else { continue }
            windows.append([
                "id": windowNumber,
                "app": owner,
                "title": title,
                "x": Int(bounds.origin.x.rounded()),
                "y": Int(bounds.origin.y.rounded()),
                "w": Int(bounds.width.rounded()),
                "h": Int(bounds.height.rounded()),
                "frontmost": frontPID == ownerPID,
                // The list only includes on-screen windows, so none are minimized.
                "minimized": false,
            ])
        }
        return ToolResults.success(["windows": windows])
    }

    /// Lightweight window summaries for the `new_window` wait condition.
    /// Returns nil when the window server list is unavailable.
    public static func waitWindows(limit: Int = 80) -> [WaitWindow]? {
        let ownPID = getpid()
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var result: [WaitWindow] = []
        for info in raw {
            guard result.count < limit else { break }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard ownerPID > 0, ownerPID != ownPID else { continue }
            let number = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            guard number > 0 else { continue }
            let app = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard !app.isEmpty else { continue }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            result.append(WaitWindow(id: number, app: app, title: title))
        }
        return result
    }

    /// Owner pid of the frontmost layer-0 window that is not `excluded`.
    /// Used when Mac's own panel is key and `frontmostApplication` points at
    /// Mac itself.
    public static func frontmostWindowOwnerPID(excluding excluded: pid_t) -> pid_t? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in raw {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard ownerPID > 0, ownerPID != excluded else { continue }
            if let boundsDictionary = info[kCGWindowBounds as String] as? [String: Any],
               let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary),
               bounds.width < 8 || bounds.height < 8 {
                continue
            }
            return ownerPID
        }
        return nil
    }

    // MARK: - window_focus

    public static func focus(_ args: ToolArguments) async -> ToolResult {
        do {
            let appQuery = try args.optionalString("app")
            let titleQuery = try args.optionalString("title")

            let app: NSRunningApplication
            if let appQuery, !appQuery.isEmpty {
                guard let found = AppResolver.runningApp(named: appQuery) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No running app matches that name.")
                }
                app = found
            } else {
                guard let front = AppResolver.frontmostOtherApp() else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No frontmost app is available.")
                }
                app = front
            }

            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)

            var targetWindow: AXUIElement?
            if let titleQuery, !AX.normalizeTitle(titleQuery).isEmpty {
                try requireAccessibility()
                let windows = AX.windows(of: appElement)
                guard let matched = AX.matchWindow(titleQuery, in: windows) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No open window matches that title.")
                }
                targetWindow = matched
            } else if AX.isTrusted {
                targetWindow = AX.focusedWindow(of: appElement) ?? AX.windows(of: appElement).first
            }

            _ = AppResolver.requestActivate(app)

            if let targetWindow {
                AXUIElementSetMessagingTimeout(targetWindow, AX.messagingTimeout)
                _ = AX.setBool(targetWindow, AX.mainAttr, true)
                _ = AX.perform(AX.raiseAction, on: targetWindow)
                _ = AX.setElement(appElement, AX.focusedWindowAttr, targetWindow)
                _ = AX.setElement(appElement, AX.mainWindowAttr, targetWindow)
            }

            let frontmost = await AppResolver.pollFrontmost(pid: app.processIdentifier, timeout: 1.5)
            guard frontmost else {
                return ToolResults.failure(
                    ToolErrorCode.targetNotFocused,
                    "The app could not be brought to the front.",
                    extra: ["frontmost": false]
                )
            }
            return ToolResults.success(["frontmost": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The window could not be focused.")
        }
    }

    // MARK: - window_arrange

    public static func arrange(_ args: ToolArguments) async -> ToolResult {
        do {
            try requireAccessibility()
            let rawPosition = try args.requiredString("position")
            guard let position = WindowPosition(rawValue: rawPosition.lowercased()) else {
                throw ToolFailure(
                    ToolErrorCode.badArguments,
                    "'position' must be left, right, top, bottom, maximize, minimize, center or fullscreen."
                )
            }
            let appQuery = try args.optionalString("app")
            let titleQuery = try args.optionalString("title")

            let app: NSRunningApplication
            if let appQuery, !appQuery.isEmpty {
                guard let found = AppResolver.runningApp(named: appQuery) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No running app matches that name.")
                }
                app = found
            } else {
                guard let front = AppResolver.frontmostOtherApp() else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No frontmost app is available.")
                }
                app = front
            }

            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
            let windows = AX.windows(of: appElement)

            let window: AXUIElement
            if let titleQuery, !AX.normalizeTitle(titleQuery).isEmpty {
                guard let matched = AX.matchWindow(titleQuery, in: windows) else {
                    throw ToolFailure(ToolErrorCode.targetNotFound, "No open window matches that title.")
                }
                window = matched
            } else if let focused = AX.focusedWindow(of: appElement) {
                window = focused
            } else if let first = windows.first {
                window = first
            } else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "The app has no open window.")
            }
            AXUIElementSetMessagingTimeout(window, AX.messagingTimeout)

            let originalFrame = AX.frame(of: window)
                ?? windowFrameFromList(pid: app.processIdentifier, title: AX.title(of: window))
                ?? CGRect(x: 0, y: 0, width: 800, height: 600)

            switch position {
            case .minimize:
                guard AX.setBool(window, AX.minimizedAttr, true) else {
                    throw ToolFailure(ToolErrorCode.failed, "The window could not be minimized.")
                }
                try? await Task.sleep(for: .milliseconds(120))
                let frame = AX.frame(of: window) ?? originalFrame
                return ToolResults.success(frameOutput(frame))

            case .fullscreen:
                if AX.boolAttribute(window, AX.minimizedAttr) ?? false {
                    _ = AX.setBool(window, AX.minimizedAttr, false)
                }
                _ = AppResolver.requestActivate(app)
                _ = AX.setBool(window, AX.mainAttr, true)
                _ = AX.perform(AX.raiseAction, on: window)
                // Toggling an already-full-screen window would leave full screen.
                if AX.boolAttribute(window, AX.fullscreenAttr) == true {
                    try? await Task.sleep(for: .milliseconds(120))
                    let frame = AX.frame(of: window) ?? originalFrame
                    return ToolResults.success(frameOutput(frame))
                }
                _ = await AppResolver.pollFrontmost(pid: app.processIdentifier, timeout: 0.5)
                guard AX.perform(AX.toggleFullScreenAction, on: window) else {
                    throw ToolFailure(ToolErrorCode.failed, "Full screen is not available for this window.")
                }
                var frame = originalFrame
                for _ in 0..<6 {
                    try? await Task.sleep(for: .milliseconds(200))
                    if let current = AX.frame(of: window) {
                        frame = current
                        if current.width >= originalFrame.width && current.height >= originalFrame.height {
                            if current != originalFrame { break }
                        }
                    }
                }
                _ = await AppResolver.pollFrontmost(pid: app.processIdentifier, timeout: 0.6)
                return ToolResults.success(frameOutput(frame))

            case .left, .right, .top, .bottom, .maximize, .center:
                if AX.boolAttribute(window, AX.minimizedAttr) ?? false {
                    _ = AX.setBool(window, AX.minimizedAttr, false)
                    try? await Task.sleep(for: .milliseconds(80))
                }
                let currentFrame = AX.frame(of: window) ?? originalFrame

                guard let visibleFrame = ScreenGeometry.visibleQuartzFrame(containing: currentFrame),
                      let target = ScreenGeometry.targetFrame(
                        for: position,
                        visibleFrame: visibleFrame,
                        currentFrame: currentFrame
                      ) else {
                    throw ToolFailure(ToolErrorCode.failed, "The screen bounds could not be determined.")
                }

                guard AX.setFrame(window, target) else {
                    throw ToolFailure(ToolErrorCode.failed, "The window could not be resized or moved.")
                }
                var performed = AX.frame(of: window) ?? target
                if !framesClose(performed, target) {
                    try? await Task.sleep(for: .milliseconds(120))
                    performed = AX.frame(of: window) ?? performed
                    if !framesClose(performed, target) {
                        // Apps sometimes clamp the first resize; one retry settles it.
                        _ = AX.setFrame(window, target)
                        try? await Task.sleep(for: .milliseconds(80))
                        performed = AX.frame(of: window) ?? performed
                    }
                }
                return ToolResults.success(frameOutput(performed))
            }
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The window could not be arranged.")
        }
    }

    // MARK: - Helpers

    static func requireAccessibility() throws {
        guard AX.isTrusted else {
            throw ToolFailure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
    }

    static func framesClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 4) -> Bool {
        abs(a.origin.x - b.origin.x) <= tolerance
            && abs(a.origin.y - b.origin.y) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }

    static func frameOutput(_ rect: CGRect) -> [String: Any] {
        [
            "x": Int(rect.origin.x.rounded()),
            "y": Int(rect.origin.y.rounded()),
            "w": Int(rect.width.rounded()),
            "h": Int(rect.height.rounded()),
        ]
    }

    static func windowFrameFromList(pid: pid_t, title: String) -> CGRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let wanted = AX.normalizeTitle(title)
        var fallback: CGRect?
        for info in raw {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard ownerPID == pid else { continue }
            guard let boundsDictionary = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) else { continue }
            if bounds.width < 8 || bounds.height < 8 { continue }
            let candidateTitle = AX.normalizeTitle((info[kCGWindowName as String] as? String) ?? "")
            if !wanted.isEmpty && candidateTitle == wanted {
                return bounds
            }
            if fallback == nil {
                fallback = bounds
            }
        }
        return fallback
    }
}
