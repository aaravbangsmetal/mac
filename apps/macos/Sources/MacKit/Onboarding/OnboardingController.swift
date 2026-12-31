import AppKit
import SwiftUI

/// Owns the single Onboarding window.
///
/// Shown on first launch (when `hasCompletedOnboarding` is false) and from the
/// menu bar later. Finishing or closing the window records `didOnboard` and
/// releases the regular activation policy.
@MainActor
public final class OnboardingController: NSWindowController, NSWindowDelegate {
    private static var sharedController: OnboardingController?

    /// Defaults flag written once onboarding is finished or closed.
    public static let didOnboardKey = SettingsDefaultsKey.didOnboard

    public static var hasCompletedOnboarding: Bool {
        UserDefaults.standard.bool(forKey: SettingsDefaultsKey.didOnboard)
    }

    public static func show() {
        let controller = sharedController ?? OnboardingController()
        sharedController = controller
        let isVisible = controller.window?.isVisible ?? false
        if !isVisible {
            AppActivationPolicy.enter()
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        L10n.shared.adoptLanguageIfUnset(fromReplyLanguage: SettingsStore.shared.language)
        window.title = L10n.shared.t(.onboardingWelcomeTitle)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 520, height: 420)
        window.center()
        super.init(window: window)
        window.delegate = self
        let hostingView = NSHostingView(rootView: OnboardingView { [weak self] in
            self?.finish()
        })
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    public func windowWillClose(_ notification: Notification) {
        UserDefaults.standard.set(true, forKey: SettingsDefaultsKey.didOnboard)
        AppActivationPolicy.leave()
    }

    private func finish() {
        UserDefaults.standard.set(true, forKey: SettingsDefaultsKey.didOnboard)
        window?.close()
    }
}
