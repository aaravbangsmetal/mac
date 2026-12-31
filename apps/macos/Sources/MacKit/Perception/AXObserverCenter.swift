import Foundation
import AppKit
import ApplicationServices

/// Metadata-only Accessibility and app-activation events.
///
/// Events never carry screen text, values, titles or pixels; callers that need
/// fresh context read it themselves when an event arrives.
public enum PerceptionEvent: Equatable, Sendable {
    case appActivated(appName: String, pid: pid_t)
    case focusedWindowChanged
    case focusedElementChanged
    case windowCreated
    case titleChanged
    case valueChanged
    case menuOpened
    case menuClosed
    case destroyed

    /// Stable, log-safe name for the event kind.
    public var kind: String {
        switch self {
        case .appActivated:
            return "appActivated"
        case .focusedWindowChanged:
            return "focusedWindowChanged"
        case .focusedElementChanged:
            return "focusedElementChanged"
        case .windowCreated:
            return "windowCreated"
        case .titleChanged:
            return "titleChanged"
        case .valueChanged:
            return "valueChanged"
        case .menuOpened:
            return "menuOpened"
        case .menuClosed:
            return "menuClosed"
        case .destroyed:
            return "destroyed"
        }
    }

    /// Maps an Accessibility notification name to a perception event.
    /// Returns `nil` for notifications this center does not observe.
    public static func from(notificationName: String) -> PerceptionEvent? {
        switch notificationName {
        case kAXFocusedUIElementChangedNotification:
            return .focusedElementChanged
        case kAXFocusedWindowChangedNotification:
            return .focusedWindowChanged
        case kAXWindowCreatedNotification:
            return .windowCreated
        case kAXTitleChangedNotification:
            return .titleChanged
        case kAXValueChangedNotification:
            return .valueChanged
        case kAXMenuOpenedNotification:
            return .menuOpened
        case kAXMenuClosedNotification:
            return .menuClosed
        case kAXUIElementDestroyedNotification:
            return .destroyed
        default:
            return nil
        }
    }
}

/// Observes the frontmost application's Accessibility notifications and
/// application activation/termination, debouncing bursts into one callback.
@MainActor
public final class AXObserverCenter {
    /// Called on the main actor after a quiet debounce window.
    public var onChange: ((PerceptionEvent) -> Void)?

    /// Quiet period before a coalesced event is delivered.
    public var debounceInterval: TimeInterval = 0.12

    /// The process currently observed by the AX observer, if any.
    public private(set) var observedPid: pid_t?

    /// Reflects the current Accessibility trust state.
    public var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    private var isRunning = false
    private var appElement: AXUIElement?
    private var focusedWindowElement: AXUIElement?
    private var focusedElement: AXUIElement?
    private var pendingEvent: PerceptionEvent?

    // Touched on the main actor and read from deinit, which is nonisolated.
    private nonisolated(unsafe) var observer: AXObserver?
    private nonisolated(unsafe) var debounceTask: Task<Void, Never>?
    private nonisolated(unsafe) var workspaceTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceCenter: NotificationCenter?

    public init() {}

    deinit {
        debounceTask?.cancel()
        if let observer {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
        }
        if let workspaceCenter {
            for token in workspaceTokens {
                workspaceCenter.removeObserver(token)
            }
        }
    }

    /// Starts observing. A no-op while Accessibility access is not trusted;
    /// call again after the user grants access.
    public func start() {
        guard !isRunning else { return }
        guard AXIsProcessTrusted() else { return }
        isRunning = true
        pendingEvent = nil
        registerWorkspaceObservers()
        if let app = NSWorkspace.shared.frontmostApplication {
            let pid = app.processIdentifier
            if pid != getpid() {
                installObserver(for: pid)
            }
        }
    }

    /// Stops observing and releases every observer and run-loop source.
    public func stop() {
        isRunning = false
        debounceTask?.cancel()
        debounceTask = nil
        pendingEvent = nil
        unregisterWorkspaceObservers()
        teardownObserver()
    }

    // MARK: - Workspace notifications

    private func registerWorkspaceObservers() {
        guard workspaceTokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        workspaceCenter = center
        let activate = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let name = app.localizedName ?? ""
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                self?.handleAppActivated(name: name, pid: pid)
            }
        }
        let terminate = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                self?.handleAppTerminated(pid: pid)
            }
        }
        workspaceTokens = [activate, terminate]
    }

    private func unregisterWorkspaceObservers() {
        if let workspaceCenter {
            for token in workspaceTokens {
                workspaceCenter.removeObserver(token)
            }
        }
        workspaceTokens = []
        workspaceCenter = nil
    }

    private func handleAppActivated(name: String, pid: pid_t) {
        guard isRunning, pid != getpid() else { return }
        if observedPid != pid {
            installObserver(for: pid)
        }
        schedule(.appActivated(appName: name, pid: pid))
    }

    private func handleAppTerminated(pid: pid_t) {
        guard isRunning, pid == observedPid else { return }
        teardownObserver()
        schedule(.destroyed)
    }

    // MARK: - Accessibility observer

    private func installObserver(for pid: pid_t) {
        teardownObserver()
        guard AXIsProcessTrusted() else { return }

        var newObserver: AXObserver?
        guard AXObserverCreate(pid, perceptionAXCallback, &newObserver) == .success,
              let newObserver else {
            return
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        for name in Self.appNotificationNames {
            AXObserverAddNotification(newObserver, app, name as CFString, refcon)
        }

        let focusedWindow = AccessibilityRead.element(app, kAXFocusedWindowAttribute)
        if let focusedWindow {
            AccessibilityRead.setMessagingTimeout(focusedWindow, 0.2)
            for name in Self.windowNotificationNames {
                AXObserverAddNotification(newObserver, focusedWindow, name as CFString, refcon)
            }
        }

        let focused = AccessibilityRead.element(app, kAXFocusedUIElementAttribute)
        if let focused {
            AccessibilityRead.setMessagingTimeout(focused, 0.2)
            for name in Self.elementNotificationNames {
                AXObserverAddNotification(newObserver, focused, name as CFString, refcon)
            }
        }

        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(newObserver),
            .commonModes
        )

        observer = newObserver
        observedPid = pid
        appElement = app
        focusedWindowElement = focusedWindow
        focusedElement = focused
    }

    private func teardownObserver() {
        if let observer {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
        }
        observer = nil
        observedPid = nil
        appElement = nil
        focusedWindowElement = nil
        focusedElement = nil
    }

    private static let appNotificationNames: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXTitleChangedNotification,
        kAXValueChangedNotification,
        kAXMenuOpenedNotification,
        kAXMenuClosedNotification,
        kAXUIElementDestroyedNotification,
    ]

    private static let windowNotificationNames: [String] = [
        kAXTitleChangedNotification,
        kAXFocusedUIElementChangedNotification,
        kAXUIElementDestroyedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
    ]

    private static let elementNotificationNames: [String] = [
        kAXTitleChangedNotification,
        kAXValueChangedNotification,
        kAXUIElementDestroyedNotification,
    ]

    /// Entry point from the C callback. Runs on the main actor.
    fileprivate func receiveAXNotification(_ name: String) {
        guard isRunning, let event = PerceptionEvent.from(notificationName: name) else { return }
        schedule(event)
        // Focus moves to controls inside menus, popovers and new windows.
        // Subscribe to the newly focused element/window so their value and
        // title changes keep arriving as callbacks.
        if event == .focusedElementChanged || event == .focusedWindowChanged || event == .windowCreated {
            refreshFocusSubscriptions()
        }
    }

    /// Adds notification subscriptions for the current focused window and
    /// focused element without recreating the app observer. Duplicate adds
    /// are harmless and the retained references are replaced.
    private func refreshFocusSubscriptions() {
        guard isRunning, let observer, let pid = observedPid else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.appNotificationNames {
            AXObserverAddNotification(observer, app, name as CFString, refcon)
        }
        if let window = AccessibilityRead.element(app, kAXFocusedWindowAttribute) {
            AccessibilityRead.setMessagingTimeout(window, 0.2)
            for name in Self.windowNotificationNames {
                AXObserverAddNotification(observer, window, name as CFString, refcon)
            }
            focusedWindowElement = window
        }
        if let element = AccessibilityRead.element(app, kAXFocusedUIElementAttribute) {
            AccessibilityRead.setMessagingTimeout(element, 0.2)
            for name in Self.elementNotificationNames {
                AXObserverAddNotification(observer, element, name as CFString, refcon)
            }
            focusedElement = element
        }
    }

    // MARK: - Debounce

    private func schedule(_ event: PerceptionEvent) {
        if let pendingEvent {
            if Self.priority(of: pendingEvent) <= Self.priority(of: event) {
                self.pendingEvent = event
            }
        } else {
            pendingEvent = event
        }

        debounceTask?.cancel()
        let seconds = max(0, min(debounceInterval, 10))
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.flushPending()
        }
    }

    private func flushPending() {
        guard isRunning, let event = pendingEvent else { return }
        pendingEvent = nil
        debounceTask = nil
        onChange?(event)
    }

    private static func priority(of event: PerceptionEvent) -> Int {
        switch event {
        case .appActivated:
            return 7
        case .destroyed:
            return 6
        case .focusedWindowChanged:
            return 5
        case .windowCreated:
            return 4
        case .focusedElementChanged:
            return 3
        case .titleChanged:
            return 2
        case .valueChanged:
            return 1
        case .menuClosed:
            return 1
        case .menuOpened:
            return 1
        }
    }
}

/// C callback for an AX observer. The observed notifications arrive on the
/// main run loop; hop to the main actor before touching center state.
private func perceptionAXCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let name = notification as String
    let center = Unmanaged<AXObserverCenter>.fromOpaque(refcon).takeUnretainedValue()
    Task { @MainActor in
        center.receiveAXNotification(name)
    }
}

/// Small, typed wrappers around the C Accessibility attribute API.
enum AccessibilityRead {
    static func copyValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success else { return nil }
        return value
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let value = copyValue(element, attribute) else { return nil }
        return value as? String
    }

    static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let value = copyValue(element, attribute) else { return nil }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyValue(element, attribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        guard let value = copyValue(element, attribute) else { return nil }
        return value as? [AXUIElement]
    }

    static func setMessagingTimeout(_ element: AXUIElement, _ seconds: Float) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }
}
