import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Thin, defensive wrappers around the Accessibility C API plus role naming.
/// Every call fails soft (nil / empty) so a hung or hostile app can only cost
/// one short messaging timeout, never a crash.
public enum AX {
    /// Per-call messaging timeout so a busy app cannot freeze the main actor.
    public static let messagingTimeout: Float = 0.25
    public static let maxElements = 250
    public static let maxDepth = 12
    public static let maxNodes = 1500
    public static let traversalBudgetMilliseconds = 1500

    public static let roleAttr = kAXRoleAttribute as String
    public static let subroleAttr = kAXSubroleAttribute as String
    public static let titleAttr = kAXTitleAttribute as String
    public static let descriptionAttr = kAXDescriptionAttribute as String
    public static let valueAttr = kAXValueAttribute as String
    public static let placeholderAttr = kAXPlaceholderValueAttribute as String
    public static let positionAttr = kAXPositionAttribute as String
    public static let sizeAttr = kAXSizeAttribute as String
    public static let childrenAttr = kAXChildrenAttribute as String
    public static let windowsAttr = kAXWindowsAttribute as String
    public static let parentAttr = kAXParentAttribute as String
    public static let focusedAttr = kAXFocusedAttribute as String
    public static let focusedWindowAttr = kAXFocusedWindowAttribute as String
    public static let mainWindowAttr = kAXMainWindowAttribute as String
    public static let focusedUIElementAttr = kAXFocusedUIElementAttribute as String
    public static let mainAttr = kAXMainAttribute as String
    public static let minimizedAttr = kAXMinimizedAttribute as String
    public static let fullscreenAttr = "AXFullScreen"
    public static let expandedAttr = "AXExpanded"
    public static let disclosureLevelAttr = "AXDisclosureLevel"
    public static let selectedAttr = "AXSelected"
    public static let markCharAttr = "AXMenuItemMarkChar"
    public static let identifierAttr = "AXIdentifier"
    public static let roleDescriptionAttr = "AXRoleDescription"
    public static let enabledAttr = "AXEnabled"
    public static let menuBarAttr = "AXMenuBar"
    public static let menuAttr = "AXMenu"
    public static let visibleChildrenAttr = "AXVisibleChildren"
    public static let verticalScrollBarAttr = "AXVerticalScrollBar"
    public static let horizontalScrollBarAttr = "AXHorizontalScrollBar"
    public static let orientationAttr = "AXOrientation"
    public static let closeButtonAttr = "AXCloseButton"
    public static let pressAction = kAXPressAction as String
    public static let raiseAction = kAXRaiseAction as String
    public static let toggleFullScreenAction = "AXToggleFullScreen"

    public static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Asks macOS to show the Accessibility permission prompt. The key is the
    /// documented option name; using it as a literal avoids the mutable
    /// global that Swift 6 rejects as unsafe shared state.
    public static func requestTrustPrompt() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success else { return nil }
        return value
    }

    public static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let value = copyAttribute(element, attribute) else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if let attributed = value as? NSAttributedString { return attributed.string }
        return nil
    }

    public static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let value = copyAttribute(element, attribute) else { return nil }
        if let number = value as? NSNumber { return number.boolValue }
        return value as? Bool
    }

    public static func intAttribute(_ element: AXUIElement, _ attribute: String) -> Int? {
        guard let value = copyAttribute(element, attribute) else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        return value as? Int
    }

    public static func doubleAttribute(_ element: AXUIElement, _ attribute: String) -> Double? {
        guard let value = copyAttribute(element, attribute) else { return nil }
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    public static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyAttribute(element, attribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    public static func elementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let value = copyAttribute(element, attribute),
              CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    public static func children(of element: AXUIElement) -> [AXUIElement] {
        elementArrayAttribute(element, childrenAttr)
    }

    /// Global top-left frame of an element, when it reports a sane position
    /// and size.
    public static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copyAttribute(element, positionAttr),
              let sizeValue = copyAttribute(element, sizeAttr),
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        let positionAX = unsafeDowncast(positionValue, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeValue, to: AXValue.self)
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionAX, .cgPoint, &point),
              AXValueGetValue(sizeAX, .cgSize, &size) else { return nil }
        guard point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite else { return nil }
        return CGRect(origin: point, size: size)
    }

    public static func setPosition(_ element: AXUIElement, _ origin: CGPoint) -> Bool {
        var point = origin
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(element, positionAttr as CFString, value) == .success
    }

    public static func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        var value = size
        guard let sizeValue = AXValueCreate(.cgSize, &value) else { return false }
        return AXUIElementSetAttributeValue(element, sizeAttr as CFString, sizeValue) == .success
    }

    /// Resizes first and then positions, re-applying the position once because
    /// some apps clamp the size before honouring the move.
    public static func setFrame(_ element: AXUIElement, _ frame: CGRect) -> Bool {
        let sizeOK = setSize(element, frame.size)
        let firstPositionOK = setPosition(element, frame.origin)
        _ = setPosition(element, frame.origin)
        return sizeOK && firstPositionOK
    }

    public static func setString(_ element: AXUIElement, _ attribute: String, _ value: String) -> Bool {
        AXUIElementSetAttributeValue(element, attribute as CFString, value as CFString) == .success
    }

    public static func setBool(_ element: AXUIElement, _ attribute: String, _ value: Bool) -> Bool {
        let flag: CFBoolean = value ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(element, attribute as CFString, flag) == .success
    }

    public static func setElement(_ element: AXUIElement, _ attribute: String, _ value: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
    }

    public static func perform(_ action: String, on element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }

    public static func actions(of element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let names else { return [] }
        return (names as? [String]) ?? []
    }

    public static func subrole(of element: AXUIElement) -> String? {
        stringAttribute(element, subroleAttr)
    }

    public static func isEnabled(_ element: AXUIElement) -> Bool {
        boolAttribute(element, enabledAttr) ?? true
    }

    /// Structural menu and popover containers. They are not controls, but
    /// their children are reachable only when the parent is open.
    public static func isTransientContainerRole(_ role: String) -> Bool {
        role == "AXMenu" || role == "AXMenuBar" || role == "AXPopover"
    }

    public static func supportsPress(_ element: AXUIElement) -> Bool {
        actions(of: element).contains(pressAction)
    }

    public static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    // MARK: - Roles

    public static func isSecure(role: String, subrole: String?) -> Bool {
        if role == "AXSecureTextField" { return true }
        if let subrole, subrole == "AXSecureTextField" { return true }
        return false
    }

    /// Protocol short role names. Unknown AX roles fall back to their name
    /// without the "AX" prefix.
    public static func shortRole(role: String, subrole: String?) -> String {
        switch role {
        case "AXButton": return "button"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton", "AXMenuButton": return "popup"
        case "AXMenuItem", "AXMenuBarItem": return "menu item"
        case "AXTextField":
            return isSecure(role: role, subrole: subrole) ? "secure" : "text field"
        case "AXSecureTextField": return "secure"
        case "AXTextArea": return "text area"
        case "AXStaticText", "AXHeading": return "text"
        case "AXLink": return "link"
        case "AXSlider": return "slider"
        case "AXIncrementor": return "stepper"
        case "AXComboBox": return "combo box"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXTabGroup": return "tab group"
        case "AXRadioGroup": return "radio group"
        case "AXImage": return "image"
        default:
            if role.hasPrefix("AX") {
                return String(role.dropFirst(2)).lowercased()
            }
            return role.lowercased()
        }
    }

    /// True when the focused UI element of an app, or one of its ancestors,
    /// is a secure text field. Never reads the value.
    public static func focusedElementIsSecure(pid: pid_t) -> Bool {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)
        guard var element = focusedUIElement(of: appElement) else { return false }
        var depth = 0
        while depth < 6 {
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            let role = stringAttribute(element, roleAttr) ?? ""
            let subrole = stringAttribute(element, subroleAttr)
            if isSecure(role: role, subrole: subrole) { return true }
            guard let parent = elementAttribute(element, parentAttr) else { break }
            element = parent
            depth += 1
        }
        return false
    }

    // MARK: - Windows

    public static func windows(of appElement: AXUIElement) -> [AXUIElement] {
        elementArrayAttribute(appElement, windowsAttr)
    }

    public static func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        if let focused = elementAttribute(appElement, focusedWindowAttr) { return focused }
        if let main = elementAttribute(appElement, mainWindowAttr) { return main }
        return windows(of: appElement).first
    }

    public static func focusedUIElement(of appElement: AXUIElement) -> AXUIElement? {
        elementAttribute(appElement, focusedUIElementAttr)
    }

    public static func title(of window: AXUIElement) -> String {
        stringAttribute(window, titleAttr) ?? ""
    }

    public static func normalizeTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Exact title match first, then a case-insensitive contains match. With
    /// no title, the first window is returned.
    public static func matchWindow(_ title: String?, in windows: [AXUIElement]) -> AXUIElement? {
        guard let title, !normalizeTitle(title).isEmpty else { return windows.first }
        let wanted = normalizeTitle(title)
        var containsMatch: AXUIElement?
        for window in windows {
            let candidate = normalizeTitle(Self.title(of: window))
            if candidate == wanted { return window }
            if containsMatch == nil, candidate.contains(wanted) { containsMatch = window }
        }
        return containsMatch
    }
}

/// The app and window a read or window action is aimed at.
public struct AXTarget {
    public let app: NSRunningApplication
    public let appElement: AXUIElement
    public let window: AXUIElement
    public let pid: pid_t
    public let appName: String
    public let windowTitle: String
    public let windowFrame: CGRect?
    public let windows: [AXUIElement]
}

/// Resolves an app (by name, or the frontmost non-Mac app) and one of its
/// windows (focused by default, or matched by title).
@MainActor
public enum AXWindowResolver {
    public static func resolve(app query: String?, title: String?) throws -> AXTarget {
        guard AX.isTrusted else {
            throw ToolFailure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
        let running: NSRunningApplication
        if let query, !query.isEmpty {
            guard let found = AppResolver.runningApp(named: query) else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No running app matches that name.")
            }
            running = found
        } else {
            guard let front = AppResolver.frontmostOtherApp() else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No frontmost app is available to read.")
            }
            running = front
        }

        let appElement = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        let allWindows = AX.windows(of: appElement)
        guard !allWindows.isEmpty else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "The app has no readable window.")
        }

        let window: AXUIElement
        if let title, !AX.normalizeTitle(title).isEmpty {
            guard let matched = AX.matchWindow(title, in: allWindows) else {
                throw ToolFailure(ToolErrorCode.targetNotFound, "No open window matches that title.")
            }
            window = matched
        } else {
            var candidate = AX.focusedWindow(of: appElement) ?? allWindows[0]
            if !allWindows.contains(where: { CFEqual($0, candidate) }) {
                candidate = allWindows[0]
            }
            window = candidate
        }
        AXUIElementSetMessagingTimeout(window, AX.messagingTimeout)

        let appName = running.localizedName ?? running.bundleIdentifier ?? "Unknown"
        return AXTarget(
            app: running,
            appElement: appElement,
            window: window,
            pid: running.processIdentifier,
            appName: appName,
            windowTitle: AX.title(of: window),
            windowFrame: AX.frame(of: window),
            windows: allWindows
        )
    }
}
