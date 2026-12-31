import ApplicationServices
import CoreGraphics
import Foundation

/// Parses and formats element references of the form "#12".
public enum ElementReference {
    public static let maxID = 100_000

    public static func parse(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.first == "#" else { return nil }
        let digits = trimmed.dropFirst()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard let value = Int(digits), value >= 1, value <= maxID else { return nil }
        return value
    }

    public static func format(_ id: Int) -> String {
        "#\(id)"
    }
}

/// The `#N` table from the most recent successful `screen_read`. Elements are
/// bound to the app and window that were read; a failed read clears the table
/// so stale references can never act on a different window.
@MainActor
public final class ElementStore {
    public struct Entry {
        public let id: Int
        public let element: AXUIElement
        public let role: String
        public let axRole: String
        public let title: String
        public let value: String
        public let frame: CGRect
        public let isSecure: Bool
        public let window: AXUIElement?
        /// Process that owns the element; copies the read's pid when an entry
        /// does not carry one of its own.
        public let pid: pid_t?
        /// Compact structural state such as `checked`, `selected`, `expanded`
        /// or `disabled` read from Accessibility. Never screen content.
        public let state: String
        /// AX actions reported by AXUIElementCopyActionNames for this element.
        public let actions: [String]
        /// AXSelected when the element reports it; nil when unsupported.
        public let selected: Bool?
        /// AXExpanded (or disclosure level for disclosure controls); nil when unsupported.
        public let expanded: Bool?
        /// AXChecked when derivable from AXMenuItemMarkChar or checkbox/radio value.
        public let checked: Bool?
        /// The current AXValue as text; empty when absent or secure.
        public var currentValue: String { value }

        public init(
            id: Int,
            element: AXUIElement,
            role: String,
            axRole: String,
            title: String,
            value: String,
            frame: CGRect,
            isSecure: Bool,
            window: AXUIElement?,
            pid: pid_t? = nil,
            state: String = "",
            actions: [String] = [],
            selected: Bool? = nil,
            expanded: Bool? = nil,
            checked: Bool? = nil
        ) {
            self.id = id
            self.element = element
            self.role = role
            self.axRole = axRole
            self.title = title
            self.value = value
            self.frame = frame
            self.isSecure = isSecure
            self.window = window
            self.pid = pid
            self.state = state
            self.actions = actions
            self.selected = selected
            self.expanded = expanded
            self.checked = checked
        }
    }

    public static let maxEntries = 250

    public private(set) var entries: [Entry] = []
    private var byID: [Int: Entry] = [:]
    public private(set) var pid: pid_t?
    public private(set) var appName: String?
    public private(set) var windowTitle: String?
    public private(set) var window: AXUIElement?
    public private(set) var isPopulated = false
    /// Observation generation this table was read at. A different generation
    /// after a window, app, display or scale change invalidates all entries.
    public private(set) var generation: UInt64 = 0
    /// Target binding issued by the most recent successful read. Cleared on
    /// every failed read and replaced by the next successful read.
    public private(set) var issuedTargetToken: IssuedTargetToken?

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    /// The pid of the app from the most recent successful read, while its
    /// references are still valid. `nil` when no read has succeeded.
    public var currentPID: pid_t? {
        isPopulated ? pid : nil
    }

    public func isCurrent(generation: UInt64) -> Bool {
        isPopulated && self.generation == generation
    }

    public func replace(
        entries: [Entry],
        pid: pid_t,
        appName: String,
        windowTitle: String,
        window: AXUIElement?,
        generation: UInt64 = 0,
        issuedTargetToken: IssuedTargetToken? = nil
    ) {
        let limited = Array(entries.prefix(Self.maxEntries))
        let reindexed = limited.enumerated().map { index, entry in
            Entry(
                id: index + 1,
                element: entry.element,
                role: entry.role,
                axRole: entry.axRole,
                title: entry.title,
                value: entry.value,
                frame: entry.frame,
                isSecure: entry.isSecure,
                window: entry.window ?? window,
                pid: entry.pid ?? pid,
                state: entry.state,
                actions: entry.actions,
                selected: entry.selected,
                expanded: entry.expanded,
                checked: entry.checked
            )
        }
        self.entries = reindexed
        self.byID = Dictionary(uniqueKeysWithValues: reindexed.map { ($0.id, $0) })
        self.pid = pid
        self.appName = appName
        self.windowTitle = windowTitle
        self.window = window
        self.generation = generation
        self.issuedTargetToken = issuedTargetToken
        self.isPopulated = true
    }

    public func invalidate() {
        entries = []
        byID = [:]
        pid = nil
        appName = nil
        windowTitle = nil
        window = nil
        generation = 0
        issuedTargetToken = nil
        isPopulated = false
    }

    /// Opaque identity of the window for the current successful read, if any.
    public var windowIdentity: String? {
        isPopulated ? issuedTargetToken?.windowIdentity : nil
    }

    /// Opaque target token for the current successful read, if any.
    public var targetToken: String? {
        isPopulated ? issuedTargetToken?.token : nil
    }

    /// True only for the token issued by the latest successful read, and only
    /// while any supplied live facts still agree with that read's binding.
    public func validateTargetToken(
        _ token: String?,
        pid: pid_t? = nil,
        windowIdentity: String? = nil,
        generation: UInt64? = nil
    ) -> Bool {
        guard isPopulated, let token else { return false }
        return TargetTokenPolicy.matches(
            issuedTargetToken,
            token: token,
            processID: pid,
            windowIdentity: windowIdentity,
            observationGeneration: generation
        )
    }

    public func resolve(_ reference: String) -> Entry? {
        guard isPopulated, let id = ElementReference.parse(reference) else { return nil }
        return byID[id]
    }

    public func metadata(for reference: String) -> Entry? {
        resolve(reference)
    }
}
