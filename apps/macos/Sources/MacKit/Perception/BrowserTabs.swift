import Foundation
import AppKit
import ApplicationServices

/// A browser tab discovered through the Accessibility tree.
public struct TabSummary: Equatable, Sendable {
    public let appName: String
    public let windowTitle: String
    public let tabTitle: String
    public let isSelected: Bool
    public let pid: pid_t
    public let windowIndex: Int
    public let tabIndex: Int

    public init(
        appName: String,
        windowTitle: String,
        tabTitle: String,
        isSelected: Bool,
        pid: pid_t,
        windowIndex: Int,
        tabIndex: Int
    ) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.tabTitle = tabTitle
        self.isSelected = isSelected
        self.pid = pid
        self.windowIndex = windowIndex
        self.tabIndex = tabIndex
    }
}

/// Pure tab filtering, dedupe, ordering and compact formatting helpers.
/// These do not touch Accessibility and are safe to test in isolation.
public enum TabLogic {
    private struct Identity: Hashable {
        let appName: String
        let pid: pid_t
        let windowIndex: Int
        let tabIndex: Int
    }

    /// Whether a tab matches the optional filters. Strings are matched
    /// case-insensitively; empty filter strings are ignored.
    public static func matches(
        _ tab: TabSummary,
        appName: String? = nil,
        tabTitleContains: String? = nil,
        windowTitleContains: String? = nil,
        selectedOnly: Bool = false
    ) -> Bool {
        if selectedOnly && !tab.isSelected { return false }
        if let appName {
            let needle = appName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty,
               tab.appName.compare(needle, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame {
                return false
            }
        }
        if let tabTitleContains {
            let needle = tabTitleContains.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty,
               tab.tabTitle.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                return false
            }
        }
        if let windowTitleContains {
            let needle = windowTitleContains.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty,
               tab.windowTitle.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                return false
            }
        }
        return true
    }

    /// Filters tabs in their existing order.
    public static func filter(
        _ tabs: [TabSummary],
        appName: String? = nil,
        tabTitleContains: String? = nil,
        windowTitleContains: String? = nil,
        selectedOnly: Bool = false
    ) -> [TabSummary] {
        tabs.filter {
            matches(
                $0,
                appName: appName,
                tabTitleContains: tabTitleContains,
                windowTitleContains: windowTitleContains,
                selectedOnly: selectedOnly
            )
        }
    }

    /// Removes duplicate entries with the same app, process, window and tab
    /// index, keeping the first occurrence.
    public static func deduped(_ tabs: [TabSummary]) -> [TabSummary] {
        var seen = Set<Identity>()
        var result: [TabSummary] = []
        result.reserveCapacity(tabs.count)
        for tab in tabs {
            let identity = Identity(
                appName: tab.appName.lowercased(),
                pid: tab.pid,
                windowIndex: tab.windowIndex,
                tabIndex: tab.tabIndex
            )
            if seen.insert(identity).inserted {
                result.append(tab)
            }
        }
        return result
    }

    /// Deterministic order: app name, process, window index, tab index.
    public static func ordered(_ tabs: [TabSummary]) -> [TabSummary] {
        tabs.sorted { a, b in
            let appOrder = a.appName.compare(b.appName, options: [.caseInsensitive, .diacriticInsensitive])
            if appOrder != .orderedSame { return appOrder == .orderedAscending }
            if a.pid != b.pid { return a.pid < b.pid }
            if a.windowIndex != b.windowIndex { return a.windowIndex < b.windowIndex }
            if a.tabIndex != b.tabIndex { return a.tabIndex < b.tabIndex }
            let titleOrder = a.tabTitle.compare(b.tabTitle, options: [.caseInsensitive])
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return a.windowTitle.compare(b.windowTitle, options: [.caseInsensitive]) == .orderedAscending
        }
    }

    /// Picks the best tab for app name + title substring, preferring sorted order.
    public static func bestMatch(
        in tabs: [TabSummary],
        appName: String,
        tabTitleContains: String
    ) -> TabSummary? {
        let candidates = ordered(
            filter(deduped(tabs), appName: appName, tabTitleContains: tabTitleContains)
        )
        return candidates.first
    }

    /// Collapses whitespace/newlines and bounds length for context lines.
    public static func clean(_ text: String, maxLength: Int = 120) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard maxLength > 0 else { return "" }
        guard collapsed.count > maxLength else { return collapsed }
        let prefix = collapsed.prefix(maxLength - 1)
        return String(prefix) + "…"
    }

    /// One compact context line: `App — Window: tab (selected)`.
    public static func line(for tab: TabSummary) -> String {
        let app = clean(tab.appName, maxLength: 60)
        let window = clean(tab.windowTitle, maxLength: 80)
        let title = clean(tab.tabTitle, maxLength: 100)
        let suffix = tab.isSelected ? " (selected)" : ""
        return "\(app) — \(window): \(title)\(suffix)"
    }

    /// Ordered, deduped tab lines joined by newlines, capped at `limit` tabs.
    public static func digest(_ tabs: [TabSummary], limit: Int = 8) -> String {
        guard limit > 0 else { return "" }
        let unique = ordered(deduped(tabs))
        return unique.prefix(limit).map(line(for:)).joined(separator: "\n")
    }
}

/// Discovers, selects and wakes browser tab groups through Accessibility.
/// Nothing here assumes a particular app name or bundle identifier.
@MainActor
public enum BrowserTabs {
    private struct FoundTab {
        let element: AXUIElement
        let summary: TabSummary
    }

    private static let maxDepth = 10
    private static let maxNodesPerWindow = 800
    private static let perWindowBudget: TimeInterval = 0.75

    /// Returns tabs for regular running apps whose AX trees contain a tab
    /// group. Bounded in depth, node count and time per window.
    public static func listTabs(limitApps: Int = 12) -> [TabSummary] {
        guard limitApps > 0, AXIsProcessTrusted() else { return [] }
        wakeChromiumAccessibility()
        let found = scanFoundTabs(limitApps: limitApps)
        return TabLogic.ordered(TabLogic.deduped(found.map(\.summary)))
    }

    /// Finds a matching tab, presses/selects it, then re-reads the tree to
    /// verify that the tab reports as selected.
    public static func selectTab(appName: String, tabTitleContains: String) async -> Bool {
        guard AXIsProcessTrusted() else { return false }
        wakeChromiumAccessibility()
        let found = scanFoundTabs(limitApps: 12)
        let summaries = found.map(\.summary)
        guard let target = TabLogic.bestMatch(
            in: summaries,
            appName: appName,
            tabTitleContains: tabTitleContains
        ),
        let match = found.first(where: { $0.summary == target }) else {
            return false
        }

        let element = match.element
        _ = AXUIElementPerformAction(element, kAXPressAction as CFString)
        _ = AXUIElementSetAttributeValue(element, kAXSelectedAttribute as CFString, kCFBooleanTrue)

        try? await Task.sleep(nanoseconds: 80_000_000)

        let after = listTabs(limitApps: 12)
        let sameTabSelected = after.contains {
            $0.isSelected
                && $0.pid == target.pid
                && $0.windowIndex == target.windowIndex
                && $0.tabIndex == target.tabIndex
        }
        if sameTabSelected { return true }
        return after.contains {
            $0.isSelected && TabLogic.matches($0, appName: appName, tabTitleContains: tabTitleContains)
        }
    }

    /// Asks every running app that understands either accessibility
    /// compatibility switch to expose its full AX tree. Failures are ignored.
    public static func wakeChromiumAccessibility() {
        guard AXIsProcessTrusted() else { return }
        let ownPid = getpid()
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier != ownPid {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AccessibilityRead.setMessagingTimeout(element, 0.2)
            _ = AXUIElementSetAttributeValue(
                element,
                "AXEnhancedUserInterface" as CFString,
                kCFBooleanTrue
            )
            _ = AXUIElementSetAttributeValue(
                element,
                "AXManualAccessibility" as CFString,
                kCFBooleanTrue
            )
        }
    }

    // MARK: - Scanning

    private static func scanFoundTabs(limitApps: Int) -> [FoundTab] {
        let ownPid = getpid()
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPid }
            .sorted { a, b in
                let left = a.localizedName ?? ""
                let right = b.localizedName ?? ""
                if left != right { return left < right }
                return a.processIdentifier < b.processIdentifier
            }

        var results: [FoundTab] = []
        for app in running.prefix(max(0, limitApps)) {
            let pid = app.processIdentifier
            let appName = app.localizedName ?? app.bundleIdentifier ?? ""
            let appElement = AXUIElementCreateApplication(pid)
            AccessibilityRead.setMessagingTimeout(appElement, 0.2)

            guard let windows = AccessibilityRead.elements(appElement, kAXWindowsAttribute) else {
                continue
            }
            for (windowIndex, window) in windows.enumerated() {
                AccessibilityRead.setMessagingTimeout(window, 0.2)
                let title = (AccessibilityRead.string(window, kAXTitleAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                let deadline = ProcessInfo.processInfo.systemUptime + perWindowBudget
                var nextTabIndex = 0
                var visited = 0
                // Breadth-first keeps shallow tab strips reachable before deep web content.
                var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
                var head = 0

                while head < queue.count {
                    if visited >= maxNodesPerWindow || ProcessInfo.processInfo.systemUptime > deadline {
                        break
                    }
                    let current = queue[head]
                    head += 1
                    visited += 1
                    if current.depth > maxDepth { continue }

                    let element = current.element
                    if current.depth > 0 {
                        AccessibilityRead.setMessagingTimeout(element, 0.2)
                    }
                    let role = AccessibilityRead.string(element, kAXRoleAttribute) ?? ""
                    if role == kAXTabGroupRole {
                        nextTabIndex = collectTabs(
                            in: element,
                            appName: appName,
                            windowTitle: title,
                            pid: pid,
                            windowIndex: windowIndex,
                            startingTabIndex: nextTabIndex,
                            into: &results
                        )
                        continue
                    }

                    guard current.depth < maxDepth,
                          let children = AccessibilityRead.elements(element, kAXChildrenAttribute),
                          !children.isEmpty else {
                        continue
                    }
                    for child in children {
                        queue.append((child, current.depth + 1))
                    }
                }
            }
        }
        return results
    }

    private static func collectTabs(
        in group: AXUIElement,
        appName: String,
        windowTitle: String,
        pid: pid_t,
        windowIndex: Int,
        startingTabIndex: Int,
        into results: inout [FoundTab]
    ) -> Int {
        guard let children = AccessibilityRead.elements(group, kAXChildrenAttribute) else {
            return startingTabIndex
        }
        var tabIndex = startingTabIndex
        for child in children {
            let role = AccessibilityRead.string(child, kAXRoleAttribute) ?? ""
            guard role == "AXTab" || role == kAXRadioButtonRole else { continue }
            let title = tabTitle(of: child)
            let selected = AccessibilityRead.bool(child, kAXSelectedAttribute)
                ?? AccessibilityRead.bool(child, kAXValueAttribute)
                ?? false
            let summary = TabSummary(
                appName: appName,
                windowTitle: windowTitle,
                tabTitle: title,
                isSelected: selected,
                pid: pid,
                windowIndex: windowIndex,
                tabIndex: tabIndex
            )
            results.append(FoundTab(element: child, summary: summary))
            tabIndex += 1
        }
        return tabIndex
    }

    private static func tabTitle(of element: AXUIElement) -> String {
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let value = AccessibilityRead.string(element, attribute) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }

    /// Compact context lines for the engine.
    public static func digest(tabs: [TabSummary], limit: Int = 8) -> String {
        TabLogic.digest(tabs, limit: limit)
    }
}
