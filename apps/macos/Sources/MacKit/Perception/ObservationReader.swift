import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Reads the current foreground app, focused window, display/scale and
/// permission state into an `ObservationSnapshot`. All reads are defensive and
/// bounded; nothing here stores or logs content.
@MainActor
public enum ObservationReader {
    public static func snapshot() -> ObservationSnapshot {
        let front = AppResolver.frontmostOtherApp()
        let pid = front?.processIdentifier
        let appName = front.flatMap { $0.localizedName } ?? front?.bundleIdentifier ?? ""
        let bundleID = front?.bundleIdentifier
        let window = focusedWindow(pid: pid)
        let display = ScreenGeometry.displayInfo(containingQuartz: window?.frame)
        let displayID = display?.displayID ?? CGMainDisplayID()
        let scale = Double(display?.scale ?? 1)
        return ObservationSnapshot(
            pid: pid,
            appName: appName,
            bundleID: bundleID,
            windowKey: window?.key ?? "",
            displayID: displayID,
            scale: scale > 0 ? scale : 1,
            accessibilityTrusted: AX.isTrusted,
            screenRecordingAllowed: CGPreflightScreenCaptureAccess(),
            secureInputActive: InputDriver.isSecureEventInputEnabled
        )
    }

    struct WindowObservation {
        let key: String
        let frame: CGRect?
    }

    /// Identifies the focused window of `pid`. Uses the Accessibility focused
    /// window when possible and matches it to its window number; without
    /// Accessibility, falls back to the topmost layer-0 window of the process.
    /// The key changes when the user switches windows within one app.
    static func focusedWindow(pid: pid_t?) -> WindowObservation? {
        guard let pid, pid > 0, pid != getpid() else { return nil }
        let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        var windows: [(number: Int, frame: CGRect, title: String)] = []
        for info in infos {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard owner == pid else { continue }
            let number = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            guard number > 0,
                  let boundsDictionary = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary),
                  bounds.width >= 8, bounds.height >= 8 else { continue }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            windows.append((number: number, frame: bounds, title: title))
        }
        guard !windows.isEmpty else { return nil }

        var targetFrame: CGRect?
        var targetTitle = ""
        if AX.isTrusted {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, 0.15)
            if let focused = AX.focusedWindow(of: appElement) {
                AXUIElementSetMessagingTimeout(focused, 0.15)
                targetFrame = AX.frame(of: focused)
                targetTitle = AX.title(of: focused)
            }
        }

        if let targetFrame {
            if let matched = windows.first(where: { framesClose($0.frame, targetFrame) }) {
                return WindowObservation(key: "w\(matched.number)", frame: matched.frame)
            }
            let key = "f:\(Int(targetFrame.origin.x.rounded())),\(Int(targetFrame.origin.y.rounded())),\(Int(targetFrame.width.rounded())),\(Int(targetFrame.height.rounded())):\(targetTitle)"
            return WindowObservation(key: key, frame: targetFrame)
        }
        let top = windows[0]
        return WindowObservation(key: "w\(top.number)", frame: top.frame)
    }

    private static func framesClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(a.origin.x - b.origin.x) <= tolerance
            && abs(a.origin.y - b.origin.y) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}
