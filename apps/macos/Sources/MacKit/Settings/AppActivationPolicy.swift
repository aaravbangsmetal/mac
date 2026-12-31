import AppKit

/// Reference-counted activation policy for a menu bar app.
///
/// Mac normally runs as an `.accessory` app with no Dock icon. Regular windows
/// (Settings, Onboarding) call `enter()` when they appear and `leave()` when
/// they close; the policy returns to `.accessory` once the last one closes.
@MainActor
public enum AppActivationPolicy {
    private static var entrants = 0

    /// The number of open windows currently requesting regular activation.
    public static var activeWindowCount: Int { entrants }

    /// Requests regular activation. Balance every call with `leave()`.
    public static func enter() {
        entrants += 1
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Releases one `enter()`. Returns to `.accessory` when none remain.
    public static func leave() {
        entrants = max(0, entrants - 1)
        guard entrants == 0 else { return }
        NSApp.setActivationPolicy(.accessory)
    }
}
