import AppKit
import SwiftUI

/// Owns the single Settings window.
///
/// The window is created once and reused: `show(tab:)` reopens it, selects the
/// requested pane and brings the app forward as a regular app. Closing the
/// window hands activation back through `AppActivationPolicy`.
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var sharedController: SettingsWindowController?

    let selection: SettingsSelection

    /// Shows (or reopens) Settings and selects `tab` when given.
    public static func show(tab: SettingsTab? = nil) {
        let controller = sharedController ?? SettingsWindowController()
        sharedController = controller
        if let tab {
            controller.selection.tab = tab
        }
        let isVisible = controller.window?.isVisible ?? false
        if !isVisible {
            AppActivationPolicy.enter()
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public init(initialTab: SettingsTab = .general) {
        let selection = SettingsSelection(tab: initialTab)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.shared.t(.settingsTitle)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 480)
        window.isRestorable = false
        if !window.setFrameUsingName("SettingsWindow") {
            window.center()
        }
        window.setFrameAutosaveName("SettingsWindow")

        let hostingView = NSHostingView(rootView: SettingsView(selection: selection))
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView

        self.selection = selection
        super.init(window: window)
        window.delegate = self
    }

    public required init?(coder: NSCoder) {
        self.selection = SettingsSelection(tab: .general)
        super.init(coder: coder)
    }

    public func windowWillClose(_ notification: Notification) {
        AppActivationPolicy.leave()
    }
}
