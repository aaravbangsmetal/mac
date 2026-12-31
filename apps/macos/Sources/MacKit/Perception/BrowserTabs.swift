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

/// Why the last focus observation did or did not ground to the intended tab.
public enum TabFocusState: Equatable, Sendable {
    case focused
    case tabMissing
    case tabNotSelected
    case appNotFrontmost
    case wrongWindow
}

/// What an imperative Accessibility probe saw for a grounded tab target.
/// `selectedTab` is the tab currently selected in the target window, not the
/// tab that was requested.
public struct TabFocusObservation: Equatable, Sendable {
    public let frontmostPid: pid_t?
    public let focusedWindowMatchesTarget: Bool
    public let selectedTab: TabSummary?

    public init(
        frontmostPid: pid_t?,
        focusedWindowMatchesTarget: Bool,
        selectedTab: TabSummary?
    ) {
        self.frontmostPid = frontmostPid
        self.focusedWindowMatchesTarget = focusedWindowMatchesTarget
        self.selectedTab = selectedTab
    }
}

/// Bounded recovery policy for selecting and focusing a tab. Every retry
/// re-grounds the target before touching the tree again.
public struct TabRecoveryPolicy: Equatable, Sendable {
    public let maxAttempts: Int

    public init(maxAttempts: Int = 3) {
        self.maxAttempts = max(1, maxAttempts)
    }

    public func shouldRetry(after state: TabFocusState, attempt: Int) -> Bool {
        guard attempt < maxAttempts else { return false }
        return state != .focused
    }
}

/// Why a tab selection could not produce a usable, grounded tab.
public enum TabSelectionFailure: String, Equatable, Sendable {
    case accessibilityUnavailable
    case targetNotFound
    case notSelected
    case notFocused
}

/// Result of grounding, selecting, focusing and verifying one tab.
public struct TabSelectionResult: Equatable, Sendable {
    public let selected: Bool
    public let focused: Bool
    public let state: TabFocusState?
    public let failure: TabSelectionFailure?
    public let tab: TabSummary?
    public let attempts: Int

    public init(
        selected: Bool,
        focused: Bool,
        state: TabFocusState? = nil,
        failure: TabSelectionFailure? = nil,
        tab: TabSummary? = nil,
        attempts: Int = 0
    ) {
        self.selected = selected
        self.focused = focused
        self.state = state
        self.failure = failure
        self.tab = tab
        self.attempts = attempts
    }

    public var verified: Bool {
        selected && focused && state == .focused && failure == nil
    }

    public var recovered: Bool {
        verified && attempts > 1
    }
}

/// Outcome of checking a bridge snapshot against the grounded Accessibility
/// tab title before trusting the snapshot identity for later page actions.
public enum TabIdentityVerification: Equatable, Sendable {
    case verified
    case missingIdentity
    case titleMismatch
    case windowUnfocused
    case tabChanged
}

/// Opaque tab references issued from one listing. References are never reused
/// and resolve only against the latest listing, so an old reference cannot
/// silently point at a different tab after windows or tabs are reordered.
public struct TabReferenceIndex: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let reference: String
        public let tab: TabSummary

        init(reference: String, tab: TabSummary) {
            self.reference = reference
            self.tab = tab
        }
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func issue(
        for tabs: [TabSummary],
        next: inout Int
    ) -> [Entry] {
        entries = []
        var issued: [Entry] = []
        issued.reserveCapacity(tabs.count)
        for tab in tabs {
            let reference = "tab-\(next)"
            next += 1
            let entry = Entry(reference: reference, tab: tab)
            entries.append(entry)
            issued.append(entry)
        }
        return issued
    }

    public func tab(for reference: String) -> TabSummary? {
        entries.first(where: { $0.reference == reference })?.tab
    }
}

/// Pure tab filtering, dedupe, ordering, grounding and compact formatting
/// helpers. These do not touch Accessibility and are safe to test in isolation.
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
        tabTitleContains: String,
        windowTitleContains: String? = nil
    ) -> TabSummary? {
        let candidates = ordered(
            filter(
                deduped(tabs),
                appName: appName,
                tabTitleContains: tabTitleContains,
                windowTitleContains: windowTitleContains
            )
        )
        return candidates.first
    }

    /// Re-grounds a previously listed tab in a fresh scan. Exact structural
    /// position wins; otherwise a unique match by process, app and title is
    /// accepted even when windows were reordered or the window title changed.
    /// Duplicate titles with no unique grounding return nil rather than
    /// guessing another window's tab.
    public static func locate(_ target: TabSummary, in tabs: [TabSummary]) -> TabSummary? {
        let exact = tabs.filter { tab in
            tab.pid == target.pid
                && normalizedCase(tab.appName) == normalizedCase(target.appName)
                && normalizedCase(tab.windowTitle) == normalizedCase(target.windowTitle)
                && tab.windowIndex == target.windowIndex
                && tab.tabIndex == target.tabIndex
                && titlesMatch(tab.tabTitle, target.tabTitle)
        }
        if exact.count == 1 { return exact[0] }

        let candidates = tabs.filter { tab in
            tab.pid == target.pid
                && normalizedCase(tab.appName) == normalizedCase(target.appName)
                && titlesMatch(tab.tabTitle, target.tabTitle)
        }
        guard !candidates.isEmpty else { return nil }

        let targetWindow = normalizedCase(target.windowTitle)
        if !targetWindow.isEmpty {
            let sameWindow = candidates.filter { normalizedCase($0.windowTitle) == targetWindow }
            if sameWindow.count == 1 { return sameWindow[0] }
            if sameWindow.count > 1 {
                let samePosition = sameWindow.filter {
                    $0.windowIndex == target.windowIndex && $0.tabIndex == target.tabIndex
                }
                return samePosition.count == 1 ? samePosition[0] : nil
            }
        }
        if candidates.count == 1 { return candidates[0] }
        return nil
    }

    /// Collapses whitespace/newlines and bounds length for context lines.
    public static func clean(_ text: String, maxLength: Int = 120) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard maxLength > 0 else { return "" }
        guard collapsed.count <= maxLength else {
            let prefix = collapsed.prefix(maxLength - 1)
            return String(prefix) + "…"
        }
        return collapsed
    }

    /// Whether two titles (window titles or page titles) can safely be treated
    /// as the same label. Comparison folds case, diacritics and whitespace and
    /// accepts a word-boundary or truncated prefix, never an arbitrary match.
    public static func titlesMatch(_ a: String, _ b: String) -> Bool {
        let left = titleParts(a)
        let right = titleParts(b)
        if left.value.isEmpty || right.value.isEmpty { return left.value == right.value }
        if left.value == right.value { return true }
        let shorter = left.value.count <= right.value.count ? left : right
        let longer = left.value.count <= right.value.count ? right : left
        guard shorter.value.count >= 4, longer.value.hasPrefix(shorter.value) else { return false }
        if shorter.truncated || longer.truncated { return true }
        let boundary = longer.value.index(longer.value.startIndex, offsetBy: shorter.value.count)
        let next = longer.value[boundary]
        return next.isWhitespace || next.isPunctuation
    }

    /// Checks that a bridge snapshot carries a document identity and, when both
    /// sides have a title, that its page title agrees with the grounded tab title.
    public static func verifySnapshotIdentity(
        snapshot: DOMSnapshot,
        expectedTabTitle: String
    ) -> TabIdentityVerification {
        guard snapshot.identity != nil else { return .missingIdentity }
        let expected = titleParts(expectedTabTitle).value
        let observed = titleParts(snapshot.title).value
        if expected.isEmpty || observed.isEmpty { return .verified }
        return titlesMatch(expected, observed) ? .verified : .titleMismatch
    }

    /// Identity mismatches are retried boundedly by re-focusing the grounded
    /// tab; a missing document identity is never retried and never accepted.
    public static func shouldRetryIdentityVerification(
        _ result: TabIdentityVerification,
        attempt: Int,
        maxAttempts: Int = 2
    ) -> Bool {
        guard attempt < max(1, maxAttempts) else { return false }
        switch result {
        case .titleMismatch, .windowUnfocused, .tabChanged:
            return true
        case .verified, .missingIdentity:
            return false
        }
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

    /// One referenced tab line: `[tab-3] App — Window: tab (selected)`.
    public static func referenceLine(_ reference: String, for tab: TabSummary) -> String {
        let safeReference = clean(reference, maxLength: 40)
        return "[\(safeReference)] \(line(for: tab))"
    }

    /// Issued tab lines with their opaque references, in listing order. The
    /// plain digest stays unchanged for observation context; this variant is
    /// used by the tab tool so a caller can select an exact cross-window tab.
    public static func referenceDigest(
        _ entries: [TabReferenceIndex.Entry],
        limit: Int = 8
    ) -> String {
        guard limit > 0 else { return "" }
        return entries.prefix(limit).map { entry in
            referenceLine(entry.reference, for: entry.tab)
        }.joined(separator: "\n")
    }

    fileprivate static func normalizedCase(_ text: String) -> String {
        clean(text, maxLength: 2000)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func titleParts(_ text: String) -> (value: String, truncated: Bool) {
        var value = normalizedCase(text)
        var truncated = false
        while value.hasSuffix("…") || value.hasSuffix("...") {
            truncated = true
            if value.hasSuffix("…") {
                value.removeLast()
            } else {
                value.removeLast(3)
            }
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (value, truncated)
    }
}

/// Pure verification of focus and window grounding for a tab target.
public enum TabGrounding {
    /// Whether two summaries describe the same tab in the same window strip.
    /// Window index and window title are intentionally ignored because window
    /// order and window titles can change while a tab stays put.
    public static func isSameTabInWindow(_ a: TabSummary, _ b: TabSummary) -> Bool {
        a.pid == b.pid
            && TabLogic.normalizedCase(a.appName) == TabLogic.normalizedCase(b.appName)
            && a.tabIndex == b.tabIndex
            && TabLogic.titlesMatch(a.tabTitle, b.tabTitle)
    }

    public static func evaluate(
        target: TabSummary,
        observation: TabFocusObservation
    ) -> TabFocusState {
        guard let selected = observation.selectedTab else { return .tabMissing }
        guard isSameTabInWindow(selected, target) else { return .tabNotSelected }
        guard observation.frontmostPid == target.pid else { return .appNotFrontmost }
        guard observation.focusedWindowMatchesTarget else { return .wrongWindow }
        return .focused
    }
}

/// Discovers, selects and wakes browser tab groups through Accessibility.
/// Nothing here assumes a particular app name or bundle identifier.
@MainActor
public enum BrowserTabs {
    private struct FoundTab {
        let element: AXUIElement
        let windowElement: AXUIElement
        let summary: TabSummary
    }

    private static let maxDepth = 10
    private static let maxNodesPerWindow = 800
    private static let perWindowBudget: TimeInterval = 0.75
    private static var referenceIndex = TabReferenceIndex()
    private static var nextReferenceNumber = 1

    /// Returns tabs for regular running apps whose AX trees contain a tab
    /// group. Bounded in depth, node count and time per window.
    public static func listTabs(limitApps: Int = 12) -> [TabSummary] {
        guard limitApps > 0, AXIsProcessTrusted() else { return [] }
        wakeChromiumAccessibility()
        let found = scanFoundTabs(limitApps: limitApps)
        return TabLogic.ordered(TabLogic.deduped(found.map(\.summary)))
    }

    /// Returns tabs together with opaque references valid until the next
    /// listing. Callers pass a reference back to select the exact grounded tab
    /// across windows, even when several tabs share a title.
    public static func tabsWithReferences(
        limitApps: Int = 12
    ) -> [TabReferenceIndex.Entry] {
        let tabs = listTabs(limitApps: limitApps)
        return referenceIndex.issue(for: tabs, next: &nextReferenceNumber)
    }

    public static func tab(forReference reference: String) -> TabSummary? {
        referenceIndex.tab(for: reference)
    }

    /// Finds a matching tab, selects and focuses its window, then re-reads the
    /// tree to verify that the tab reports as selected, its window is focused
    /// and its app is frontmost. Returns false if any of those fail.
    public static func selectTab(appName: String, tabTitleContains: String) async -> Bool {
        let result = await selectTabWithRecovery(
            appName: appName,
            tabTitleContains: tabTitleContains,
            windowTitleContains: nil
        )
        return result.verified || (result.selected && result.focused)
    }

    /// Selects a tab previously listed by `tabsWithReferences`. The reference
    /// is resolved only against the latest listing and then re-grounded in a
    /// fresh scan before Accessibility is touched.
    public static func selectTab(reference: String, maxAttempts: Int = 3) async -> TabSelectionResult {
        guard AXIsProcessTrusted() else {
            return failureResult(.accessibilityUnavailable)
        }
        guard let target = referenceIndex.tab(for: reference) else {
            return failureResult(.targetNotFound)
        }
        return await selectTab(grounding: target, maxAttempts: maxAttempts)
    }

    /// Selects a tab by optional app and window filters and title substring.
    public static func selectTabWithRecovery(
        appName: String,
        tabTitleContains: String,
        windowTitleContains: String? = nil,
        maxAttempts: Int = 3
    ) async -> TabSelectionResult {
        guard AXIsProcessTrusted() else {
            return failureResult(.accessibilityUnavailable)
        }
        wakeChromiumAccessibility()
        let found = scanFoundTabs(limitApps: 12)
        let summaries = found.map(\.summary)
        guard let target = TabLogic.bestMatch(
            in: summaries,
            appName: appName,
            tabTitleContains: tabTitleContains,
            windowTitleContains: windowTitleContains
        ) else {
            return failureResult(.targetNotFound)
        }
        guard let match = findFoundTab(for: target, in: found) else {
            return failureResult(.targetNotFound)
        }
        return await selectAndVerify(target: match, policy: TabRecoveryPolicy(maxAttempts: maxAttempts))
    }

    /// Re-selects and re-focuses a tab that was already grounded. Used by
    /// identity recovery after a window or tab focus race.
    public static func selectTab(grounding target: TabSummary, maxAttempts: Int = 3) async -> TabSelectionResult {
        guard AXIsProcessTrusted() else {
            return failureResult(.accessibilityUnavailable)
        }
        wakeChromiumAccessibility()
        let found = scanFoundTabs(limitApps: 12)
        guard let match = findFoundTab(for: target, in: found) else {
            return failureResult(.targetNotFound, tab: target)
        }
        return await selectAndVerify(target: match, policy: TabRecoveryPolicy(maxAttempts: maxAttempts))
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

    // MARK: - Selection and recovery

    private static func selectAndVerify(
        target initial: FoundTab,
        policy: TabRecoveryPolicy
    ) async -> TabSelectionResult {
        var current = initial
        var attempts = 0
        var lastState: TabFocusState = .tabMissing

        for attempt in 1...policy.maxAttempts {
            attempts = attempt
            if attempt > 1 {
                let fresh = scanFoundTabs(limitApps: 12)
                if let relocated = locateFoundTab(current, in: fresh) {
                    current = relocated
                }
            }
            focusWindowAndSelect(current)
            try? await Task.sleep(nanoseconds: attempt == 1 ? 90_000_000 : 140_000_000)
            let state = verifyFocus(current)
            lastState = state
            if state == .focused {
                return TabSelectionResult(
                    selected: true,
                    focused: true,
                    state: .focused,
                    failure: nil,
                    tab: current.summary,
                    attempts: attempt
                )
            }
            if !policy.shouldRetry(after: state, attempt: attempt) {
                break
            }
        }

        let selected = lastState == .appNotFrontmost || lastState == .wrongWindow
        let failure: TabSelectionFailure = selected ? .notFocused : .notSelected
        return TabSelectionResult(
            selected: selected,
            focused: false,
            state: lastState,
            failure: failure,
            tab: current.summary,
            attempts: attempts
        )
    }

    /// Brings the app and the target window forward before selecting the tab.
    /// The follow-up probe verifies all three conditions instead of assuming
    /// that setting AX attributes took effect.
    private static func focusWindowAndSelect(_ found: FoundTab) {
        if let app = NSRunningApplication(processIdentifier: found.summary.pid) {
            _ = app.unhide()
            let raw = NSApplication.ActivationOptions.activateAllWindows.rawValue | (1 << 1)
            _ = app.activate(options: NSApplication.ActivationOptions(rawValue: raw))
        }
        let appElement = AXUIElementCreateApplication(found.summary.pid)
        AccessibilityRead.setMessagingTimeout(appElement, 0.2)
        AccessibilityRead.setMessagingTimeout(found.windowElement, 0.2)
        AccessibilityRead.setMessagingTimeout(found.element, 0.2)
        _ = AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(found.windowElement, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(found.windowElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, found.windowElement)
        _ = AXUIElementPerformAction(found.windowElement, kAXRaiseAction as CFString)
        _ = AXUIElementPerformAction(found.element, kAXPressAction as CFString)
        _ = AXUIElementSetAttributeValue(found.element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    }

    private static func verifyFocus(_ target: FoundTab) -> TabFocusState {
        let selected = AccessibilityRead.bool(target.element, kAXSelectedAttribute)
            ?? AccessibilityRead.bool(target.element, kAXValueAttribute)
            ?? false
        let appElement = AXUIElementCreateApplication(target.summary.pid)
        AccessibilityRead.setMessagingTimeout(appElement, 0.2)
        let focusedWindow = AccessibilityRead.element(appElement, kAXFocusedWindowAttribute)
        let windowIsMain = AccessibilityRead.bool(target.windowElement, kAXMainAttribute) ?? false
        let windowIsFocused = AccessibilityRead.bool(target.windowElement, kAXFocusedAttribute) ?? false
        let appIsFrontmost = AccessibilityRead.bool(appElement, kAXFrontmostAttribute) ?? false
        let focusedWindowMatches: Bool
        let windowLooksFocused = (windowIsMain || windowIsFocused) && appIsFrontmost
        if let focusedWindow {
            focusedWindowMatches = CFEqual(focusedWindow, target.windowElement) || windowLooksFocused
        } else {
            focusedWindowMatches = windowLooksFocused
        }
        let observation = TabFocusObservation(
            frontmostPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            focusedWindowMatchesTarget: focusedWindowMatches,
            selectedTab: selected ? target.summary : nil
        )
        return TabGrounding.evaluate(target: target.summary, observation: observation)
    }

    private static func findFoundTab(for target: TabSummary, in found: [FoundTab]) -> FoundTab? {
        if let exact = found.first(where: { $0.summary == target }) {
            return exact
        }
        guard let summary = TabLogic.locate(target, in: found.map(\.summary)) else {
            return nil
        }
        return found.first(where: { $0.summary == summary })
    }

    /// Finds the same live tab after a re-scan. Accessibility element identity
    /// wins, then the same window element with the same tab strip entry, then
    /// the pure stable-title grounding.
    private static func locateFoundTab(_ target: FoundTab, in found: [FoundTab]) -> FoundTab? {
        if let sameElement = found.first(where: { CFEqual($0.element, target.element) }) {
            return sameElement
        }
        if let sameWindow = found.first(where: {
            CFEqual($0.windowElement, target.windowElement)
                && TabGrounding.isSameTabInWindow($0.summary, target.summary)
        }) {
            return sameWindow
        }
        return findFoundTab(for: target.summary, in: found)
    }

    private static func failureResult(
        _ failure: TabSelectionFailure,
        tab: TabSummary? = nil,
        attempts: Int = 0
    ) -> TabSelectionResult {
        TabSelectionResult(
            selected: false,
            focused: false,
            state: nil,
            failure: failure,
            tab: tab,
            attempts: attempts
        )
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
                            windowElement: window,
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
        windowElement: AXUIElement,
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
            results.append(FoundTab(element: child, windowElement: windowElement, summary: summary))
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
