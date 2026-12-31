import Foundation

/// User-selected apps that Mac must not observe. Matching is generic: an entry
/// matches an app's localized name, its full bundle id or the last component
/// of its bundle id, case-insensitively. There is no built-in app list;
/// sensitive fields and Secure Input are handled separately from system data.
public final class PrivacyExclusions: @unchecked Sendable {
    public static let defaultsKey = "mac.excludedApps"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var excludedApps: [String] {
        get {
            (defaults.stringArray(forKey: Self.defaultsKey) ?? [])
                .map(Self.normalize)
                .filter { !$0.isEmpty }
        }
        set {
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in newValue {
                let value = Self.normalize(raw)
                guard !value.isEmpty, seen.insert(value).inserted else { continue }
                cleaned.append(value)
            }
            defaults.set(cleaned, forKey: Self.defaultsKey)
        }
    }

    public func add(_ entry: String) {
        let value = Self.normalize(entry)
        guard !value.isEmpty else { return }
        var list = excludedApps
        if !list.contains(value) {
            list.append(value)
            excludedApps = list
        }
    }

    public func remove(_ entry: String) {
        let value = Self.normalize(entry)
        guard !value.isEmpty else { return }
        excludedApps = excludedApps.filter { $0 != value }
    }

    public func isExcluded(appName: String?, bundleID: String?) -> Bool {
        let list = excludedApps
        guard !list.isEmpty else { return false }
        return list.contains { Self.matches(entry: $0, appName: appName, bundleID: bundleID) }
    }

    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func matches(entry: String, appName: String?, bundleID: String?) -> Bool {
        let needle = normalize(entry)
        guard !needle.isEmpty else { return false }
        if let appName, normalize(appName) == needle { return true }
        guard let bundleID else { return false }
        let bundle = normalize(bundleID)
        if bundle == needle { return true }
        if let tail = bundle.split(separator: ".").last, String(tail) == needle { return true }
        return false
    }
}

/// The facts about the current observation target. `generation` increases on
/// every change; references read at an older generation are invalid when the
/// change was structural (app, window, display or scale).
public struct ObservationSnapshot: Equatable, Sendable {
    public let pid: pid_t?
    public let appName: String
    public let bundleID: String?
    public let windowKey: String
    public let displayID: UInt32
    public let scale: Double
    public let accessibilityTrusted: Bool
    public let screenRecordingAllowed: Bool
    public let secureInputActive: Bool

    public init(
        pid: pid_t?,
        appName: String,
        bundleID: String?,
        windowKey: String,
        displayID: UInt32,
        scale: Double,
        accessibilityTrusted: Bool,
        screenRecordingAllowed: Bool,
        secureInputActive: Bool
    ) {
        self.pid = pid
        self.appName = appName
        self.bundleID = bundleID
        self.windowKey = windowKey
        self.displayID = displayID
        self.scale = scale
        self.accessibilityTrusted = accessibilityTrusted
        self.screenRecordingAllowed = screenRecordingAllowed
        self.secureInputActive = secureInputActive
    }
}

public struct ObservationState: Equatable, Sendable {
    public var generation: UInt64
    public var frontmostPID: pid_t?
    public var appName: String
    public var bundleID: String?
    public var windowKey: String
    public var displayID: UInt32
    public var scale: Double
    public var accessibilityTrusted: Bool
    public var screenRecordingAllowed: Bool
    public var secureInputActive: Bool
    public var excluded: Bool

    public init(
        generation: UInt64 = 0,
        frontmostPID: pid_t? = nil,
        appName: String = "",
        bundleID: String? = nil,
        windowKey: String = "",
        displayID: UInt32 = 0,
        scale: Double = 1,
        accessibilityTrusted: Bool = false,
        screenRecordingAllowed: Bool = false,
        secureInputActive: Bool = false,
        excluded: Bool = false
    ) {
        self.generation = generation
        self.frontmostPID = frontmostPID
        self.appName = appName
        self.bundleID = bundleID
        self.windowKey = windowKey
        self.displayID = displayID
        self.scale = scale
        self.accessibilityTrusted = accessibilityTrusted
        self.screenRecordingAllowed = screenRecordingAllowed
        self.secureInputActive = secureInputActive
        self.excluded = excluded
    }
}

/// Compact classification of an observation change. Only metadata leaves the
/// tracker; no titles, text or pixels are included.
public enum ObservationChange: String, Sendable, Equatable {
    case initial
    case unchanged
    case appChanged = "app_changed"
    case windowChanged = "window_changed"
    case displayChanged = "display_changed"
    case permissionChanged = "permission_changed"
    case exclusionChanged = "exclusion_changed"
    case secureInputChanged = "secure_input_changed"

    /// True when element references and numbered targets read before the
    /// change can no longer be trusted.
    public var invalidatesReferences: Bool {
        switch self {
        case .initial, .appChanged, .windowChanged, .displayChanged:
            return true
        case .unchanged, .permissionChanged, .exclusionChanged, .secureInputChanged:
            return false
        }
    }

    /// True when the change affects any observation at all (including
    /// permission or exclusion state that gates captures).
    public var isChange: Bool {
        self != .unchanged
    }
}

/// Pure transition function for the shared observation state. The hub feeds
/// it snapshots from the system; tests feed synthetic ones.
public struct ObservationTracker: Sendable {
    public private(set) var state = ObservationState()

    public init(generation: UInt64 = 0) {
        state = ObservationState(generation: generation)
    }

    /// Applies a new snapshot. Any change bumps the generation and returns the
    /// compact change kind; switching windows within one app is a window
    /// change and invalidates references.
    @discardableResult
    public mutating func apply(
        _ snapshot: ObservationSnapshot,
        excludedApps: PrivacyExclusions
    ) -> ObservationChange {
        let excluded = excludedApps.isExcluded(appName: snapshot.appName, bundleID: snapshot.bundleID)
        return apply(snapshot, excluded: excluded)
    }

    @discardableResult
    public mutating func apply(_ snapshot: ObservationSnapshot, excluded: Bool) -> ObservationChange {
        let previous = state
        let change: ObservationChange
        if previous.generation == 0 {
            change = .initial
        } else if previous.frontmostPID != snapshot.pid
            || previous.appName != snapshot.appName
            || previous.bundleID != snapshot.bundleID {
            change = .appChanged
        } else if previous.windowKey != snapshot.windowKey {
            change = .windowChanged
        } else if previous.displayID != snapshot.displayID || previous.scale != snapshot.scale {
            change = .displayChanged
        } else if previous.excluded != excluded {
            change = .exclusionChanged
        } else if previous.accessibilityTrusted != snapshot.accessibilityTrusted
            || previous.screenRecordingAllowed != snapshot.screenRecordingAllowed {
            change = .permissionChanged
        } else if previous.secureInputActive != snapshot.secureInputActive {
            change = .secureInputChanged
        } else {
            change = .unchanged
        }

        let nextGeneration = change == .unchanged ? previous.generation : previous.generation &+ 1
        state = ObservationState(
            generation: nextGeneration,
            frontmostPID: snapshot.pid,
            appName: snapshot.appName,
            bundleID: snapshot.bundleID,
            windowKey: snapshot.windowKey,
            displayID: snapshot.displayID,
            scale: snapshot.scale,
            accessibilityTrusted: snapshot.accessibilityTrusted,
            screenRecordingAllowed: snapshot.screenRecordingAllowed,
            secureInputActive: snapshot.secureInputActive,
            excluded: excluded
        )
        return change
    }

    /// Applies only an exclusion-list change when the snapshot itself is the
    /// same (for example the user edits the excluded apps setting).
    @discardableResult
    public mutating func updateExclusion(excluded: Bool) -> ObservationChange {
        guard state.excluded != excluded else { return .unchanged }
        state.excluded = excluded
        state.generation &+= 1
        return .exclusionChanged
    }

    public func referencesValid(generation: UInt64) -> Bool {
        state.generation == generation
    }
}

/// What the pure gate decides for a tool given the current observation.
public enum ObservationGate {
    /// Tools that read the screen, Accessibility tree, pixels, browser pages
    /// or screen memory, or act through them.
    public static let screenScopedTools: Set<String> = [
        "screen_read", "screen_shot", "screen_zoom", "screen_recall", "context_digest", "wait",
        "browser_snapshot", "browser_click", "browser_focus", "browser_type", "browser_select",
        "browser_scroll", "browser_tabs", "browser_tab_select",
        "ui_click", "ui_press", "ui_type", "ui_keys", "ui_focus", "ui_set_value", "ui_scroll",
        "ui_move", "ui_toggle", "ui_select", "ui_expand", "ui_collapse",
        "ui_drag", "ui_hold", "ui_move_relative", "draw_stroke",
    ]

    /// Tools whose output can expose pixels or text away from the focused
    /// window; they are blocked while Secure Input is active.
    public static let secureInputBlockedTools: Set<String> = [
        "screen_shot", "screen_zoom", "screen_recall", "wait", "context_digest",
        "browser_snapshot", "browser_tabs", "browser_tab_select",
    ]

    /// Returns a failure when the current observation target is excluded or a
    /// read would cross a protected boundary. Hidden/excluded targets produce
    /// no capture, read or recall.
    public static func check(
        tool: String,
        observation: ObservationState,
        exclusions: PrivacyExclusions
    ) -> ToolFailure? {
        let excluded = observation.excluded
            || exclusions.isExcluded(appName: observation.appName, bundleID: observation.bundleID)
        if excluded, screenScopedTools.contains(tool) {
            return ToolFailure(
                ToolErrorCode.targetExcluded,
                "The frontmost app is excluded from observation. Nothing was read or captured."
            )
        }
        if observation.secureInputActive, secureInputBlockedTools.contains(tool) {
            return ToolFailure(
                ToolErrorCode.secureField,
                "Secure keyboard entry is active; screen reads and captures are paused."
            )
        }
        return nil
    }
}
