import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Pure decisions for state-aware controls, kept testable without
/// Accessibility. A control already in the desired state is left alone.
public enum ToggleDecision {
    /// Whether a press is needed to reach `desired`. With no desired value the
    /// control is toggled; an unknown state is always pressed.
    public static func shouldPress(current: Bool?, desired: Bool?) -> Bool {
        guard let desired, let current else { return true }
        return current != desired
    }

    public static func resultingChange(before: Bool?, after: Bool?, pressed: Bool) -> Bool {
        if let before, let after { return before != after }
        return pressed
    }
}

public enum ExpandDecision {
    /// Reads expansion state from AXExpanded, falling back to AXDisclosureLevel
    /// (non-zero means expanded). Returns nil when the control exposes neither.
    public static func state(expanded: Bool?, disclosureLevel: Int?, role: String) -> Bool? {
        if let expanded { return expanded }
        if let disclosureLevel { return disclosureLevel > 0 }
        return nil
    }

    public static func shouldPress(current: Bool?, desired: Bool) -> Bool {
        guard let current else { return true }
        return current != desired
    }

    public static func resultingChange(before: Bool?, after: Bool?, desired: Bool, pressed: Bool) -> Bool {
        if let before, let after { return before != after }
        if let after { return after == desired }
        return pressed
    }
}

public enum SelectMatcher {
    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Chooses the best visible label for `option`: exact (case-insensitive),
    /// then prefix, then substring. Returns the candidate index.
    public static func match(option: String, in labels: [String]) -> Int? {
        let wanted = normalize(option)
        guard !wanted.isEmpty else { return nil }
        let normalized = labels.map(normalize)
        if let exact = normalized.firstIndex(of: wanted) { return exact }
        if let prefix = normalized.firstIndex(where: { $0.hasPrefix(wanted) }) { return prefix }
        if let contains = normalized.firstIndex(where: { $0.contains(wanted) }) { return contains }
        return nil
    }

    public static func isSelected(markChar: String?, selected: Bool?) -> Bool {
        if let markChar, !markChar.isEmpty { return true }
        if let selected { return selected }
        return false
    }
}

/// The `ui_toggle`, `ui_select`, `ui_expand` and `ui_collapse` tools. Every
/// handler reads the current state first and performs no press when the
/// control already has the desired state.
@MainActor
public enum ControlTools {
    // MARK: - ui_toggle

    public static func toggle(_ args: ToolArguments, store: ElementStore) async -> ToolResult {
        do {
            let target = try args.requiredString("target")
            var desired: Bool?
            if args.has("on") {
                guard let value = args.bool("on") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'on' must be a boolean.")
                }
                desired = value
            }
            let entry = try resolveEntry(target, store: store)
            try requireTrust()
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Toggling a secure field is not allowed.")
            }
            let before = readToggleState(entry.element, role: entry.axRole)
            let pressed = ToggleDecision.shouldPress(current: before, desired: desired)
            if !pressed {
                return ToolResults.success(
                    ["changed": false, "state": before ?? desired ?? false],
                    effect: .unknown(.axValue)
                )
            }
            let sent = try press(entry: entry, store: store, errorMessage: "The control could not be pressed.")
            if !sent {
                throw ToolFailure(ToolErrorCode.unsupported, "The control does not support a press action.")
            }
            if Task.isCancelled {
                throw ToolFailure(ToolErrorCode.cancelled, "The toggle was cancelled.")
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                throw ToolFailure(ToolErrorCode.cancelled, "The toggle was cancelled.")
            }
            let after = readToggleState(entry.element, role: entry.axRole)
            let changed = ToggleDecision.resultingChange(before: before, after: after, pressed: true)
            let state = after ?? desired ?? before ?? false
            let effect: EffectEvidence
            if let before, let after {
                effect = before == after ? .contradicted(.axValue) : .verified(.axValue)
            } else {
                effect = .unknown(.axValue)
            }
            return ToolResults.success(
                ["changed": changed, "state": state],
                effect: effect
            )
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The control could not be toggled.")
        }
    }

    // MARK: - ui_select

    public static func select(_ args: ToolArguments, store: ElementStore) async -> ToolResult {
        do {
            let target = try args.requiredString("target")
            let option = try args.requiredString("option")
            let entry = try resolveEntry(target, store: store)
            try requireTrust()
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Selecting in a secure field is not allowed.")
            }

            let popupRoles: Set<String> = ["AXPopUpButton", "AXMenuButton", "AXComboBox"]
            if popupRoles.contains(entry.axRole) {
                return try await selectFromPopup(entry: entry, option: option, store: store)
            }
            return try await selectRow(entry: entry, option: option, store: store)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The option could not be selected.")
        }
    }

    private static func selectFromPopup(
        entry: ElementStore.Entry,
        option: String,
        store: ElementStore
    ) async throws -> ToolResult {
        var items = menuItems(in: entry.element)
        if items.isEmpty {
            _ = try? press(entry: entry, store: store, errorMessage: "The menu could not be opened.")
            do {
                try await Task.sleep(for: .milliseconds(90))
            } catch {
                throw ToolFailure(ToolErrorCode.cancelled, "The selection was cancelled.")
            }
            items = openMenuItems(entry: entry, store: store)
        }
        guard !items.isEmpty else {
            throw ToolFailure(ToolErrorCode.unsupported, "The popup menu has no readable items.")
        }
        let labels = items.map { menuItemLabel($0) }
        guard let index = SelectMatcher.match(option: option, in: labels) else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "No menu option matches that text.")
        }
        let item = items[index]
        let title = labels[index]

        let popupLabel = AX.stringAttribute(entry.element, AX.valueAttr)
            ?? AX.stringAttribute(entry.element, AX.titleAttr)
            ?? ""
        let beforeSelected = SelectMatcher.isSelected(
            markChar: AX.stringAttribute(item, AX.markCharAttr),
            selected: AX.boolAttribute(item, AX.selectedAttr)
        ) || popupLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(option) == .orderedSame

        if beforeSelected {
            return ToolResults.success(
                ["changed": false, "selected": true, "option": title],
                effect: .unknown(.selection)
            )
        }

        let pressed = AX.perform(AX.pressAction, on: item)
            || AX.perform("AXPick", on: item)
        guard pressed else {
            throw ToolFailure(ToolErrorCode.failed, "The menu option could not be selected.")
        }
        do {
            try await Task.sleep(for: .milliseconds(80))
        } catch {
            throw ToolFailure(ToolErrorCode.cancelled, "The selection was cancelled.")
        }
        let afterMark = AX.stringAttribute(item, AX.markCharAttr)
        let afterPopup = AX.stringAttribute(entry.element, AX.valueAttr)
            ?? AX.stringAttribute(entry.element, AX.titleAttr)
            ?? ""
        let afterSelected: Bool?
        if let afterMark {
            afterSelected = !afterMark.isEmpty
                || afterPopup.trimmingCharacters(in: .whitespacesAndNewlines)
                    .range(of: title, options: [.caseInsensitive]) != nil
        } else if !afterPopup.isEmpty {
            afterSelected = afterPopup.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(title) == .orderedSame
                || afterPopup.range(of: title, options: [.caseInsensitive]) != nil
        } else {
            afterSelected = nil
        }
        let changed = afterSelected ?? true
        let effect: EffectEvidence
        if let afterSelected {
            effect = afterSelected ? .verified(.selection) : .contradicted(.selection)
        } else {
            effect = .unknown(.selection)
        }
        return ToolResults.success(
            ["changed": changed, "selected": afterSelected ?? true, "option": title],
            effect: effect
        )
    }

    private struct SelectCandidate {
        let element: AXUIElement
        let pressable: AXUIElement
        let label: String
    }

    private static func selectRow(
        entry: ElementStore.Entry,
        option: String,
        store: ElementStore
    ) async throws -> ToolResult {
        var candidates: [SelectCandidate] = []
        let selfLabel = firstLabel(of: entry.element) ?? entry.title
        if !selfLabel.isEmpty {
            candidates.append(SelectCandidate(
                element: entry.element,
                pressable: entry.element,
                label: selfLabel
            ))
        }
        let supported: Set<String> = ["AXRow", "AXMenuItem", "AXRadioButton", "AXStaticText", "AXCell", "AXButton"]
        var queue: [(AXUIElement, Int)] = [(entry.element, 0)]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 180 {
            let (element, depth) = queue[head]
            head += 1
            visited += 1
            AXUIElementSetMessagingTimeout(element, AX.messagingTimeout)
            if depth > 0 {
                let role = AX.stringAttribute(element, AX.roleAttr) ?? ""
                if supported.contains(role), let label = firstLabel(of: element), !label.isEmpty {
                    let pressable = pressableAncestor(of: element) ?? element
                    candidates.append(SelectCandidate(element: element, pressable: pressable, label: label))
                }
            }
            if depth < 4 {
                for child in AX.children(of: element).prefix(40) {
                    if queue.count < 300 {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
        guard !candidates.isEmpty else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "The target has no selectable options.")
        }
        guard let index = SelectMatcher.match(option: option, in: candidates.map(\.label)) else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "No selectable option matches that text.")
        }
        let chosen = candidates[index]
        let beforeSelected = readSelected(chosen.element)
        if beforeSelected == true {
            return ToolResults.success(
                ["changed": false, "selected": true, "option": chosen.label],
                effect: .unknown(.selection)
            )
        }
        var pressed = AX.perform(AX.pressAction, on: chosen.pressable)
        if !pressed, !CFEqual(chosen.element, chosen.pressable) {
            pressed = AX.perform(AX.pressAction, on: chosen.element)
        }
        if !pressed {
            _ = try? press(entry: entry, store: store, errorMessage: "The option could not be selected.")
            pressed = true
        }
        do {
            try await Task.sleep(for: .milliseconds(60))
        } catch {
            throw ToolFailure(ToolErrorCode.cancelled, "The selection was cancelled.")
        }
        let afterSelected = readSelected(chosen.element)
        let changed: Bool
        if let beforeSelected, let afterSelected {
            changed = beforeSelected != afterSelected
        } else {
            changed = afterSelected ?? true
        }
        let effect: EffectEvidence
        if let afterSelected {
            effect = afterSelected ? .verified(.selection) : .contradicted(.selection)
        } else {
            effect = .unknown(.selection)
        }
        return ToolResults.success(
            ["changed": changed, "selected": afterSelected ?? true, "option": chosen.label],
            effect: effect
        )
    }

    // MARK: - ui_expand / ui_collapse

    public static func expand(_ args: ToolArguments, store: ElementStore) async -> ToolResult {
        await setExpansion(args, store: store, desired: true)
    }

    public static func collapse(_ args: ToolArguments, store: ElementStore) async -> ToolResult {
        await setExpansion(args, store: store, desired: false)
    }

    private static func setExpansion(
        _ args: ToolArguments,
        store: ElementStore,
        desired: Bool
    ) async -> ToolResult {
        do {
            let target = try args.requiredString("target")
            let entry = try resolveEntry(target, store: store)
            try requireTrust()
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Changing a secure field is not allowed.")
            }
            let before = readExpansion(entry.element)
            if !ExpandDecision.shouldPress(current: before, desired: desired) {
                return ToolResults.success(
                    ["changed": false, "expanded": before ?? desired],
                    effect: .unknown(.axValue)
                )
            }
            var sent = AX.setBool(entry.element, AX.expandedAttr, desired)
            if !sent {
                sent = AX.perform(AX.pressAction, on: entry.element)
            }
            if !sent {
                sent = try press(entry: entry, store: store, errorMessage: "The control could not be changed.")
            }
            guard sent else {
                throw ToolFailure(ToolErrorCode.unsupported, "The control cannot expand or collapse.")
            }
            do {
                try await Task.sleep(for: .milliseconds(60))
            } catch {
                throw ToolFailure(ToolErrorCode.cancelled, "The change was cancelled.")
            }
            let after = readExpansion(entry.element)
            let changed = ExpandDecision.resultingChange(
                before: before,
                after: after,
                desired: desired,
                pressed: true
            )
            let effect: EffectEvidence
            if let before, let after {
                effect = before == after ? .contradicted(.axValue) : .verified(.axValue)
            } else if let after {
                effect = after == desired ? .verified(.axValue) : .contradicted(.axValue)
            } else {
                effect = .unknown(.axValue)
            }
            return ToolResults.success(
                ["changed": changed, "expanded": after ?? desired],
                effect: effect
            )
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The control could not be expanded or collapsed.")
        }
    }

    // MARK: - State readers

    static func readToggleState(_ element: AXUIElement, role: String) -> Bool? {
        switch role {
        case "AXCheckBox", "AXRadioButton", "AXSwitch":
            return AX.boolAttribute(element, AX.valueAttr)
                ?? AX.boolAttribute(element, AX.selectedAttr)
        case "AXMenuItem", "AXMenuBarItem":
            if let mark = AX.stringAttribute(element, AX.markCharAttr) {
                return !mark.isEmpty
            }
            return AX.boolAttribute(element, AX.selectedAttr)
        case "AXRow":
            return AX.boolAttribute(element, AX.selectedAttr)
        case "AXDisclosureTriangle":
            return AX.boolAttribute(element, AX.expandedAttr)
        default:
            if let mark = AX.stringAttribute(element, AX.markCharAttr) {
                return !mark.isEmpty
            }
            return AX.boolAttribute(element, AX.valueAttr)
                ?? AX.boolAttribute(element, AX.selectedAttr)
                ?? AX.boolAttribute(element, AX.expandedAttr)
        }
    }

    static func readExpansion(_ element: AXUIElement) -> Bool? {
        let role = AX.stringAttribute(element, AX.roleAttr) ?? ""
        return ExpandDecision.state(
            expanded: AX.boolAttribute(element, AX.expandedAttr),
            disclosureLevel: AX.intAttribute(element, AX.disclosureLevelAttr),
            role: role
        )
    }

    static func readSelected(_ element: AXUIElement) -> Bool? {
        let mark = AX.stringAttribute(element, AX.markCharAttr)
        let selected = AX.boolAttribute(element, AX.selectedAttr)
        if mark == nil && selected == nil { return nil }
        return SelectMatcher.isSelected(markChar: mark, selected: selected)
    }

    // MARK: - Helpers

    private static func requireTrust() throws {
        guard AX.isTrusted else {
            throw ToolFailure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
    }

    private static func resolveEntry(_ target: String, store: ElementStore) throws -> ElementStore.Entry {
        guard let entry = store.resolve(target) else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "No element matches \(target). Read the screen again.")
        }
        return entry
    }

    /// Presses through AXPress, falling back to a click on the element center
    /// only when the app from the last read is still frontmost.
    private static func press(
        entry: ElementStore.Entry,
        store: ElementStore,
        errorMessage: String
    ) throws -> Bool {
        if AX.perform(AX.pressAction, on: entry.element) {
            return true
        }
        let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
        if let pid = store.currentPID,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            throw ToolFailure(ToolErrorCode.targetNotFocused, "The app from the last screen read is not frontmost.")
        }
        guard InputDriver.click(at: point) else {
            throw ToolFailure(ToolErrorCode.failed, errorMessage)
        }
        return true
    }

    private static func firstLabel(of element: AXUIElement) -> String? {
        let candidates = [
            AX.stringAttribute(element, AX.titleAttr),
            AX.stringAttribute(element, AX.descriptionAttr),
            AX.stringAttribute(element, AX.valueAttr),
        ]
        for candidate in candidates {
            if let candidate {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func menuItemLabel(_ item: AXUIElement) -> String {
        let candidates = [
            AX.stringAttribute(item, AX.titleAttr),
            AX.stringAttribute(item, AX.valueAttr),
            AX.stringAttribute(item, AX.descriptionAttr),
        ]
        for candidate in candidates {
            if let candidate {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }

    private static func pressableAncestor(of element: AXUIElement) -> AXUIElement? {
        let roles: Set<String> = ["AXRow", "AXMenuItem", "AXRadioButton", "AXButton", "AXPopUpButton"]
        var current: AXUIElement? = element
        var depth = 0
        while let candidate = current, depth < 4 {
            let role = AX.stringAttribute(candidate, AX.roleAttr) ?? ""
            if roles.contains(role) { return candidate }
            current = AX.elementAttribute(candidate, AX.parentAttr)
            depth += 1
        }
        return nil
    }

    private static func menuItems(in root: AXUIElement) -> [AXUIElement] {
        var items: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        while head < queue.count, visited < 120, items.count < 60 {
            let (element, depth) = queue[head]
            head += 1
            visited += 1
            AXUIElementSetMessagingTimeout(element, AX.messagingTimeout)
            let role = AX.stringAttribute(element, AX.roleAttr) ?? ""
            if role == "AXMenuItem" {
                items.append(element)
                continue
            }
            if depth < 4 {
                for child in AX.children(of: element).prefix(30) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return items
    }

    private static func openMenuItems(entry: ElementStore.Entry, store: ElementStore) -> [AXUIElement] {
        let pid = entry.pid ?? store.currentPID ?? AX.pid(of: entry.element)
        if let pid {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
            let fromApp = menuItems(in: appElement)
            if !fromApp.isEmpty { return fromApp }
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, AX.messagingTimeout)
        if let focused = AX.focusedUIElement(of: system) {
            let fromFocused = menuItems(in: focused)
            if !fromFocused.isEmpty { return fromFocused }
        }
        return []
    }
}
