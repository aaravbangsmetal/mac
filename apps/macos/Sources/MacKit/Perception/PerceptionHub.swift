import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit

/// Pure formatter for the compact structural context digest.
public enum PerceptionDigest {
    /// Builds a short structural summary (frontmost app/window, focused
    /// element role/title, tab lines) capped at `maxChars` characters.
    public static func compose(
        appName: String,
        windowTitle: String,
        focusedRole: String,
        focusedTitle: String,
        tabs: [TabSummary],
        tabLimit: Int = 8,
        maxChars: Int = 600
    ) -> String {
        var lines: [String] = []

        let app = TabLogic.clean(appName, maxLength: 80)
        let window = TabLogic.clean(windowTitle, maxLength: 120)
        if !app.isEmpty || !window.isEmpty {
            if window.isEmpty {
                lines.append("Front: \(app)")
            } else {
                lines.append("Front: \(app) — \(window)")
            }
        }

        let role = TabLogic.clean(focusedRole, maxLength: 40)
        let title = TabLogic.clean(focusedTitle, maxLength: 100)
        if !role.isEmpty || !title.isEmpty {
            var focus = "Focus:"
            if !role.isEmpty { focus += " \(role)" }
            if !title.isEmpty { focus += " \"\(title)\"" }
            lines.append(focus)
        }

        let tabDigest = TabLogic.digest(tabs, limit: tabLimit)
        if !tabDigest.isEmpty {
            lines.append("Tabs:")
            lines.append(tabDigest)
        }

        let joined = lines.joined(separator: "\n")
        return cap(joined, maxChars: maxChars)
    }

    public static func cap(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        guard text.count > maxChars else { return text }
        let end = text.index(text.startIndex, offsetBy: maxChars - 1)
        return String(text[..<end]) + "…"
    }
}

/// Composes Accessibility observation, screen motion watching and structural
/// context summaries. Callbacks run on the main actor and carry metadata only.
@MainActor
public final class PerceptionHub {
    public var onFocusChanged: ((_ appName: String, _ windowTitle: String) -> Void)?
    public var onScreenSettled: (() -> Void)?
    public var onScreenMoving: (() -> Void)?
    public var onAXEvent: ((PerceptionEvent) -> Void)?
    /// Called on the main actor whenever the shared observation state changes
    /// (app, window, display/scale, permission, secure input or exclusion).
    public var onObservationChanged: ((_ state: ObservationState, _ change: ObservationChange) -> Void)?

    private let observerCenter = AXObserverCenter()
    private let screenWatcher = ScreenWatcher()
    private var tracker = ObservationTracker()
    public let exclusions: PrivacyExclusions
    public private(set) var observation = ObservationState()
    public private(set) var isRunning = false
    private var cachedDisplay: SCDisplay?
    private var cachedDisplayAt: TimeInterval = 0
    private static let displayCacheLifetime: TimeInterval = 10

    public init(exclusions: PrivacyExclusions = PrivacyExclusions()) {
        self.exclusions = exclusions
        observerCenter.onChange = { [weak self] event in
            self?.handleAXEvent(event)
        }
        screenWatcher.onMotion = { [weak self] motion in
            self?.handleMotion(motion)
        }
        screenWatcher.frameProvider = { [weak self] in
            await self?.captureMainDisplayImage()
        }
        _ = refreshObservation()
    }

    /// Starts Accessibility observation and screen motion polling. The
    /// coordinator calls this only while a session is active, so idle time
    /// takes no screenshots.
    public func start() {
        isRunning = true
        _ = refreshObservation()
        observerCenter.start()
        screenWatcher.start()
    }

    /// Stops both observers, keeping callbacks configured for a later start.
    public func stop() {
        isRunning = false
        observerCenter.stop()
        screenWatcher.stop()
    }

    /// True while the screen watcher is polling. Used by checks to prove that
    /// stopping a session leaves no active capture.
    public var isCapturing: Bool {
        screenWatcher.isRunning
    }

    /// Refreshes foreground app, focused window, display/scale and permission
    /// state. Any change bumps the shared generation and notifies observers.
    @discardableResult
    public func refreshObservation() -> ObservationState {
        let snapshot = ObservationReader.snapshot()
        let change = tracker.apply(snapshot, excludedApps: exclusions)
        observation = tracker.state
        if change.isChange {
            onObservationChanged?(observation, change)
        }
        return observation
    }

    /// Stops everything and releases callbacks, cached display and provider.
    public func shutdown() {
        stop()
        observerCenter.onChange = nil
        screenWatcher.onMotion = nil
        screenWatcher.frameProvider = nil
        onFocusChanged = nil
        onScreenSettled = nil
        onScreenMoving = nil
        onAXEvent = nil
        onObservationChanged = nil
        cachedDisplay = nil
        cachedDisplayAt = 0
    }

    /// Structural context summary for the engine, capped around 600 chars.
    public func digest() async -> String {
        let state = refreshObservation()
        guard !state.excluded, !state.secureInputActive else { return "" }
        let focus = focusSnapshot()
        let tabs = BrowserTabs.listTabs(limitApps: 8)
        return PerceptionDigest.compose(
            appName: focus.appName,
            windowTitle: focus.windowTitle,
            focusedRole: focus.focusedRole,
            focusedTitle: focus.focusedTitle,
            tabs: tabs
        )
    }

    /// Captures the main display, crops `region` (global top-left screen
    /// points), zooms 2x and returns JPEG data.
    public func captureZoom(region: CGRect) async -> Data? {
        let state = refreshObservation()
        guard !state.excluded, !state.secureInputActive else { return nil }
        guard CGPreflightScreenCaptureAccess() else { return nil }
        guard let display = await mainDisplay() else { return nil }
        guard let image = await captureImage(display: display) else { return nil }

        let frame = display.frame
        let scale = Double(display.width) / Double(max(1, frame.width))
        let localRegion = CGRect(
            x: region.origin.x - frame.origin.x,
            y: region.origin.y - frame.origin.y,
            width: region.width,
            height: region.height
        )
        guard let cropped = PerceptionGeometry.crop(image, regionInPoints: localRegion, scale: scale) else {
            return nil
        }
        guard let zoomed = PerceptionGeometry.zoom(cropped, factor: 2) else { return nil }
        return PerceptionGeometry.jpegData(zoomed, quality: 0.75)
    }

    // MARK: - Events

    private func handleAXEvent(_ event: PerceptionEvent) {
        onAXEvent?(event)
        switch event {
        case .valueChanged:
            return
        case .appActivated, .focusedWindowChanged, .focusedElementChanged,
             .windowCreated, .titleChanged, .destroyed, .menuOpened, .menuClosed:
            _ = refreshObservation()
            let focus = focusSnapshot()
            onFocusChanged?(focus.appName, focus.windowTitle)
        }
    }

    private func handleMotion(_ motion: ScreenMotion) {
        switch motion {
        case .moving:
            onScreenMoving?()
        case .still:
            onScreenSettled?()
        case .unknown:
            break
        }
    }

    // MARK: - Focus reading

    private struct FocusSnapshot {
        let appName: String
        let windowTitle: String
        let focusedRole: String
        let focusedTitle: String
    }

    private func focusSnapshot() -> FocusSnapshot {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return FocusSnapshot(appName: "", windowTitle: "", focusedRole: "", focusedTitle: "")
        }
        let appName = app.localizedName ?? app.bundleIdentifier ?? ""
        let pid = app.processIdentifier
        guard pid != getpid(), AXIsProcessTrusted() else {
            return FocusSnapshot(appName: appName, windowTitle: "", focusedRole: "", focusedTitle: "")
        }

        let appElement = AXUIElementCreateApplication(pid)
        AccessibilityRead.setMessagingTimeout(appElement, 0.2)

        var windowTitle = ""
        if let window = AccessibilityRead.element(appElement, kAXFocusedWindowAttribute) {
            AccessibilityRead.setMessagingTimeout(window, 0.2)
            windowTitle = AccessibilityRead.string(window, kAXTitleAttribute) ?? ""
        }

        var role = ""
        var title = ""
        if let focused = AccessibilityRead.element(appElement, kAXFocusedUIElementAttribute) {
            AccessibilityRead.setMessagingTimeout(focused, 0.2)
            role = AccessibilityRead.string(focused, kAXRoleAttribute) ?? ""
            title = AccessibilityRead.string(focused, kAXTitleAttribute) ?? ""
            if title.isEmpty {
                title = AccessibilityRead.string(focused, kAXDescriptionAttribute) ?? ""
            }
        }
        return FocusSnapshot(
            appName: appName,
            windowTitle: windowTitle,
            focusedRole: role,
            focusedTitle: title
        )
    }

    // MARK: - Screen capture

    private func mainDisplay() async -> SCDisplay? {
        let now = ProcessInfo.processInfo.systemUptime
        if let cachedDisplay, now - cachedDisplayAt < Self.displayCacheLifetime {
            return cachedDisplay
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ) else {
            return nil
        }
        let mainID = CGMainDisplayID()
        let display = content.displays.first(where: { $0.displayID == mainID })
            ?? content.displays.first
        cachedDisplay = display
        cachedDisplayAt = now
        return display
    }

    private func captureImage(display: SCDisplay, excludingApplications: [SCRunningApplication] = []) async -> CGImage? {
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludingApplications,
            exceptingWindows: []
        )
        let configuration = SCStreamConfiguration()
        configuration.width = display.width
        configuration.height = display.height
        configuration.showsCursor = false
        configuration.capturesAudio = false
        return try? await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
    }

    /// Applications whose windows must never contribute to watcher frames:
    /// Mac's own overlays and any app the user excluded from observation.
    private func excludedApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        let ownPID = getpid()
        return content.applications.filter { app in
            app.processID == ownPID
                || exclusions.isExcluded(appName: app.applicationName, bundleID: app.bundleIdentifier)
        }
    }

    private func captureMainDisplayImage() async -> CGImage? {
        guard isRunning, CGPreflightScreenCaptureAccess() else { return nil }
        guard let display = await mainDisplay() else { return nil }
        var excluded: [SCRunningApplication] = []
        if let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        ) {
            excluded = excludedApplications(in: content)
        }
        return await captureImage(display: display, excludingApplications: excluded)
    }
}
