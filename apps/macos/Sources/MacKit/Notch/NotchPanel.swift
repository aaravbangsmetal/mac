import AppKit

/// Borderless non-activating panel that hosts the notch. It floats above the
/// menu bar and fullscreen apps, stays out of captures, and is click-through
/// unless the notch is showing a real control (Allow/Deny, Open Settings).
@MainActor
final class NotchPanel: NSPanel {
    /// When true the panel accepts mouse events and may become key without
    /// activating the app, so buttons inside the notch receive clicks.
    var isInteractive: Bool = false {
        didSet {
            ignoresMouseEvents = !isInteractive
        }
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
    }

    override var canBecomeKey: Bool { isInteractive }

    override var canBecomeMain: Bool { false }
}
