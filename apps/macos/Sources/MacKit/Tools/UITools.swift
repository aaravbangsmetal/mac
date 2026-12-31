import AppKit
import Carbon
import CoreGraphics
import Foundation

/// The `ui_*` tools. Targeted actions resolve `#N` against the ElementStore;
/// keyboard input is verified against the app, window and focused element
/// from the last read and refuses secure fields. Coordinates are global
/// top-left points.
@MainActor
public final class UITools {
    private let store: ElementStore

    public init(store: ElementStore) {
        self.store = store
    }

    // MARK: - ui_click

    public func click(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            if args.has("target") {
                let target = try args.requiredString("target")
                let entry = try resolveEntry(target)
                if entry.isSecure {
                    throw ToolFailure(ToolErrorCode.secureField, "Clicking a secure field is not allowed.")
                }
                if AX.perform(AX.pressAction, on: entry.element) {
                    OverlayBridge.shared.clickHandler?(CGPoint(x: entry.frame.midX, y: entry.frame.midY))
                    let afterState = stateSignature(entry.element)
                    var output: [String: Any] = ["changed": true]
                    if !afterState.isEmpty { output["state"] = afterState }
                    // AXPress proves dispatch, not which semantic state the
                    // app adopted. Only a specific expected state verifies.
                    return ToolResults.success(output, effect: .unknown(.axValue))
                }
                let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
                try requireFrontmostMatchesLastRead()
                guard InputDriver.click(at: point) else {
                    throw ToolFailure(ToolErrorCode.failed, "The click could not be sent.")
                }
                OverlayBridge.shared.clickHandler?(point)
                return ToolResults.success([
                    "changed": true,
                    "x": Int(point.x.rounded()),
                    "y": Int(point.y.rounded()),
                ], effect: .unknown(.none))
            }
            let x = try args.requiredNumber("x")
            let y = try args.requiredNumber("y")
            try validatePoint(x: x, y: y)
            let point = CGPoint(x: x, y: y)
            guard InputDriver.click(at: point) else {
                throw ToolFailure(ToolErrorCode.failed, "The click could not be sent.")
            }
            OverlayBridge.shared.clickHandler?(point)
            return ToolResults.success([
                "changed": true,
                "x": Int(point.x.rounded()),
                "y": Int(point.y.rounded()),
            ], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The click failed.")
        }
    }

    // MARK: - ui_press

    public func press(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let target = try args.requiredString("target")
            let entry = try resolveEntry(target)
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Pressing a secure field is not allowed.")
            }
            if AX.perform(AX.pressAction, on: entry.element) {
                OverlayBridge.shared.clickHandler?(CGPoint(x: entry.frame.midX, y: entry.frame.midY))
                    let afterState = stateSignature(entry.element)
                var output: [String: Any] = ["changed": true]
                if !afterState.isEmpty { output["state"] = afterState }
                // AXPress proves dispatch, not which semantic state the app
                // adopted. Only a specific expected state verifies.
                return ToolResults.success(output, effect: .unknown(.axValue))
            }
            let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
            try requireFrontmostMatchesLastRead()
            guard InputDriver.click(at: point) else {
                throw ToolFailure(ToolErrorCode.failed, "The press could not be sent.")
            }
            OverlayBridge.shared.clickHandler?(point)
            return ToolResults.success(["changed": true], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The press failed.")
        }
    }

    // MARK: - ui_focus

    public func focus(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let target = try args.requiredString("target")
            let entry = try resolveEntry(target)
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Focusing a secure field is not allowed.")
            }
            let focused = focusEntry(entry)
            let confirmed = focused && focusedElementMatches(entry)
            return ToolResults.success(["focused": confirmed])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The element could not be focused.")
        }
    }

    // MARK: - ui_type

    public func type(_ args: ToolArguments) async -> ToolResult {
        do {
            try requireTrust()
            guard let text = args.string("text") else {
                throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid 'text'.")
            }
            let replace = args.bool("replace") ?? false
            let enter = args.bool("enter") ?? false

            var targetEntry: ElementStore.Entry?
            var intendedIdentity: EditorIdentity?
            var beforeValue: String?
            if let target = try args.optionalString("target") {
                let entry = try resolveEntry(target)
                if entry.isSecure {
                    throw ToolFailure(ToolErrorCode.secureField, "Typing into a secure field is not allowed.")
                }
                let current = AX.stringAttribute(entry.element, AX.valueAttr)
                if replace, !DraftGuard.expectedMatches(current: current, expected: entry.value) {
                    throw ToolFailure(
                        ToolErrorCode.unexpectedEdit,
                        "The field changed since it was read. Read the screen again before replacing its text."
                    )
                }
                guard focusEntry(entry) else {
                    throw ToolFailure(ToolErrorCode.failed, "The target field could not be focused.")
                }
                targetEntry = entry
                beforeValue = current
                intendedIdentity = EditorIdentity(
                    pid: entry.pid ?? store.currentPID,
                    windowTitle: store.windowTitle ?? "",
                    role: entry.axRole,
                    title: entry.title,
                    frame: entry.frame
                )
                try await pause(40)
                try verifyFocusedTarget(entry)
            } else {
                try requireFrontmostMatchesLastRead()
                let snapshot = currentEditorSnapshot()
                if snapshot.isSecure {
                    throw ToolFailure(ToolErrorCode.secureField, "The focused element is a secure field.")
                }
                intendedIdentity = snapshot.identity
                beforeValue = snapshot.value
                if replace, let identity = snapshot.identity,
                   let entry = matchingEntry(for: snapshot.element, identity: identity) {
                    if !DraftGuard.expectedMatches(current: snapshot.value, expected: entry.value) {
                        throw ToolFailure(
                            ToolErrorCode.unexpectedEdit,
                            "The field changed since it was read. Read the screen again before replacing its text."
                        )
                    }
                    beforeValue = snapshot.value
                }
            }

            try requireFrontmostMatchesLastRead()
            try requireNoSecureInput()
            if let targetEntry, targetEntry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Typing into a secure field is not allowed.")
            }

            let plan = DraftPlan.steps(text: text, replace: replace, enter: enter)
            let startPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            for step in plan {
                if Task.isCancelled {
                    throw ToolFailure(ToolErrorCode.cancelled, "Typing was cancelled.")
                }
                if InputDriver.userInterruptionDetected() {
                    throw ToolFailure(ToolErrorCode.targetChanged, "You took over the mouse or keyboard, so typing stopped.")
                }
                try verifyDraftFocus(
                    targetEntry: targetEntry,
                    identity: intendedIdentity,
                    startPID: startPID
                )
                try requireNoSecureInput()
                switch step {
                case .selectAll:
                    guard InputDriver.send(KeyChord(keyCode: CGKeyCode(kVK_ANSI_A), modifiers: .command)) else {
                        throw ToolFailure(ToolErrorCode.failed, "Select all could not be sent.")
                    }
                    try await pause(30)
                case .delete:
                    guard InputDriver.send(KeyChord(keyCode: 51)) else {
                        throw ToolFailure(ToolErrorCode.failed, "The delete key could not be sent.")
                    }
                case .type(let chunk):
                    guard await InputDriver.typeText(chunk) else {
                        if Task.isCancelled {
                            throw ToolFailure(ToolErrorCode.cancelled, "Typing was cancelled.")
                        }
                        throw ToolFailure(ToolErrorCode.failed, "Typing could not be sent.")
                    }
                case .pressReturn:
                    // Only an explicit enter=true plan contains Return.
                    try await pause(20)
                    try verifyDraftFocus(
                        targetEntry: targetEntry,
                        identity: intendedIdentity,
                        startPID: startPID
                    )
                    guard InputDriver.send(KeyChord(keyCode: 36)) else {
                        throw ToolFailure(ToolErrorCode.failed, "The return key could not be sent.")
                    }
                }
            }

            let afterValue = targetEntry.flatMap { AX.stringAttribute($0.element, AX.valueAttr) }
                ?? currentEditorValue()
            let effect: EffectEvidence
            if replace {
                effect = DraftGuard.effectAfterWrite(before: beforeValue, expected: text, actual: afterValue)
            } else if enter {
                effect = .unknown(.axValue)
            } else {
                effect = DraftGuard.effectAfterInsert(before: beforeValue, typed: text, after: afterValue)
            }
            return ToolResults.success(["changed": true], effect: effect)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "Typing failed.")
        }
    }

    // MARK: - ui_keys

    public func keys(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let raw = try args.requiredString("keys")
            guard let chord = KeyChordParser.parse(raw) else {
                throw ToolFailure(ToolErrorCode.badArguments, "Unsupported key combination.")
            }
            try requireFrontmostMatchesLastRead()
            try requireNoSecureInput()
            guard InputDriver.send(chord) else {
                throw ToolFailure(ToolErrorCode.failed, "The keys could not be sent.")
            }
            return ToolResults.success(["changed": true], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The keys could not be sent.")
        }
    }

    // MARK: - ui_set_value

    public func setValue(_ args: ToolArguments) async -> ToolResult {
        do {
            try requireTrust()
            let target = try args.requiredString("target")
            let value = try args.requiredString("value", allowEmpty: true)
            let entry = try resolveEntry(target)
            if entry.isSecure {
                throw ToolFailure(ToolErrorCode.secureField, "Changing a secure field is not allowed.")
            }
            let before = AX.stringAttribute(entry.element, AX.valueAttr)
            if !DraftGuard.expectedMatches(current: before, expected: entry.value) {
                throw ToolFailure(
                    ToolErrorCode.unexpectedEdit,
                    "The field changed since it was read. Read the screen again before replacing its value."
                )
            }
            if AX.setString(entry.element, AX.valueAttr, value) {
                let after = AX.stringAttribute(entry.element, AX.valueAttr)
                let effect = DraftGuard.effectAfterWrite(before: before, expected: value, actual: after)
                let changed: Bool
                if let after {
                    changed = after == value
                } else {
                    changed = true
                }
                return ToolResults.success(["changed": changed], effect: effect)
            }

            guard focusEntry(entry) else {
                throw ToolFailure(ToolErrorCode.failed, "The target field could not be focused.")
            }
            try await pause(40)
            try verifyFocusedTarget(entry)
            try requireFrontmostMatchesLastRead()
            try requireNoSecureInput()
            let identity = EditorIdentity(
                pid: entry.pid ?? store.currentPID,
                windowTitle: store.windowTitle ?? "",
                role: entry.axRole,
                title: entry.title,
                frame: entry.frame
            )
            let startPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let plan = DraftPlan.steps(text: value, replace: true, enter: false)
            for step in plan {
                if Task.isCancelled {
                    throw ToolFailure(ToolErrorCode.cancelled, "Setting the value was cancelled.")
                }
                if InputDriver.userInterruptionDetected() {
                    throw ToolFailure(ToolErrorCode.targetChanged, "You took over the mouse or keyboard, so setting the value stopped.")
                }
                try verifyDraftFocus(targetEntry: entry, identity: identity, startPID: startPID)
                try requireNoSecureInput()
                switch step {
                case .selectAll:
                    guard InputDriver.send(KeyChord(keyCode: CGKeyCode(kVK_ANSI_A), modifiers: .command)) else {
                        throw ToolFailure(ToolErrorCode.failed, "Select all could not be sent.")
                    }
                    try await pause(30)
                case .delete:
                    guard InputDriver.send(KeyChord(keyCode: 51)) else {
                        throw ToolFailure(ToolErrorCode.failed, "The delete key could not be sent.")
                    }
                case .type(let chunk):
                    guard await InputDriver.typeText(chunk) else {
                        if Task.isCancelled {
                            throw ToolFailure(ToolErrorCode.cancelled, "Setting the value was cancelled.")
                        }
                        throw ToolFailure(ToolErrorCode.failed, "Typing could not be sent.")
                    }
                case .pressReturn:
                    // set_value never submits; Enter is not part of this plan.
                    break
                }
            }
            let after = AX.stringAttribute(entry.element, AX.valueAttr)
            let effect = DraftGuard.effectAfterWrite(before: before, expected: value, actual: after)
            let changed = after.map { $0 == value } ?? true
            return ToolResults.success(["changed": changed], effect: effect)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The value could not be set.")
        }
    }

    // MARK: - ui_scroll

    public func scroll(_ args: ToolArguments) async -> ToolResult {
        do {
            try requireTrust()
            let raw = try args.requiredString("direction")
            guard let direction = ScrollDirection(rawValue: raw.lowercased()) else {
                throw ToolFailure(ToolErrorCode.badArguments, "'direction' must be up, down, left or right.")
            }
            let requested = try args.optionalNumber("amount") ?? 3
            let amount = Int(min(max(requested.rounded(), 1), 100))
            if let target = try args.optionalString("target") {
                let entry = try resolveEntry(target)
                try requireFrontmostMatchesLastRead()
                let before = scrollPosition(of: entry.element, direction: direction)
                let point = CGPoint(x: entry.frame.midX, y: entry.frame.midY)
                guard InputDriver.postMouseMove(to: point) else {
                    throw ToolFailure(ToolErrorCode.failed, "The pointer could not be moved to the scroll area.")
                }
                OverlayBridge.shared.pointHandler?(point.x, point.y, nil)
                try await pause(15)
                guard !InputDriver.userInterruptionDetected(),
                      let live = store.resolve(target), CFEqual(live.element, entry.element),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.pid else {
                    throw ToolFailure(ToolErrorCode.targetChanged, "Scroll interrupted. Read the screen again.")
                }
                guard InputDriver.scroll(direction: direction, amount: amount) else {
                    throw ToolFailure(ToolErrorCode.failed, "The scroll could not be sent.")
                }
                try await pause(90)
                guard !InputDriver.userInterruptionDetected(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == entry.pid else {
                    throw ToolFailure(ToolErrorCode.targetChanged, "Scroll outcome unknown. Read the screen again.")
                }
                let after = scrollPosition(of: entry.element, direction: direction)
                let effect = ScrollVerifier.evidence(before: before, after: after, direction: direction)
                let contradicted = effect.status == .contradicted
                return ToolResults.success(
                    ["changed": !contradicted, "targeted": true, "verified": effect.status == .verified],
                    effect: effect
                )
            }
            guard InputDriver.scroll(direction: direction, amount: amount) else {
                throw ToolFailure(ToolErrorCode.failed, "The scroll could not be sent.")
            }
            return ToolResults.success(["changed": true], effect: .unknown(.none))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The scroll failed.")
        }
    }

    // MARK: - ui_move

    public func move(_ args: ToolArguments) -> ToolResult {
        do {
            try requireTrust()
            let x = try args.requiredNumber("x")
            let y = try args.requiredNumber("y")
            try validatePoint(x: x, y: y)
            guard InputDriver.postMouseMove(to: CGPoint(x: x, y: y)) else {
                throw ToolFailure(ToolErrorCode.failed, "The pointer could not be moved.")
            }
            OverlayBridge.shared.pointHandler?(x, y, nil)
            return ToolResults.success(["moved": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The pointer could not be moved.")
        }
    }

    // MARK: - Draft focus helpers

    private struct EditorSnapshot {
        let element: AXUIElement?
        let identity: EditorIdentity?
        let value: String?
        let isSecure: Bool
    }

    private func currentEditorSnapshot() -> EditorSnapshot {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid() else {
            return EditorSnapshot(element: nil, identity: nil, value: nil, isSecure: false)
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        guard let focused = AX.focusedUIElement(of: appElement) else {
            return EditorSnapshot(element: nil, identity: nil, value: nil, isSecure: false)
        }
        AXUIElementSetMessagingTimeout(focused, AX.messagingTimeout)
        let role = AX.stringAttribute(focused, AX.roleAttr) ?? ""
        let subrole = AX.stringAttribute(focused, AX.subroleAttr)
        let title = AX.stringAttribute(focused, AX.titleAttr)
            ?? AX.stringAttribute(focused, AX.descriptionAttr)
            ?? ""
        let frame = AX.frame(of: focused) ?? .zero
        var windowTitle = ""
        if let window = AX.focusedWindow(of: appElement) {
            windowTitle = AX.title(of: window)
        }
        let identity = EditorIdentity(
            pid: pid,
            windowTitle: windowTitle,
            role: role,
            title: title,
            frame: frame
        )
        let secure = AX.isSecure(role: role, subrole: subrole)
        let value = secure ? nil : AX.stringAttribute(focused, AX.valueAttr)
        return EditorSnapshot(element: focused, identity: identity, value: value, isSecure: secure)
    }

    private func matchingEntry(for element: AXUIElement?, identity: EditorIdentity) -> ElementStore.Entry? {
        guard let element else { return nil }
        if let match = store.entries.first(where: { CFEqual($0.element, element) }) {
            return match
        }
        return store.entries.first { entry in
            guard let entryIdentity = entryIdentity(for: entry) else { return false }
            return DraftGuard.identityMatches(intended: entryIdentity, current: identity)
        }
    }

    private func entryIdentity(for entry: ElementStore.Entry) -> EditorIdentity? {
        EditorIdentity(
            pid: entry.pid ?? store.currentPID,
            windowTitle: store.windowTitle ?? "",
            role: entry.axRole,
            title: entry.title,
            frame: entry.frame
        )
    }

    private func currentEditorValue() -> String? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != getpid() else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        guard let focused = AX.focusedUIElement(of: appElement) else { return nil }
        AXUIElementSetMessagingTimeout(focused, AX.messagingTimeout)
        let role = AX.stringAttribute(focused, AX.roleAttr) ?? ""
        let subrole = AX.stringAttribute(focused, AX.subroleAttr)
        if AX.isSecure(role: role, subrole: subrole) { return nil }
        return AX.stringAttribute(focused, AX.valueAttr)
    }

    /// Verifies the focused element is still the intended target right after
    /// focusing it.
    private func verifyFocusedTarget(_ entry: ElementStore.Entry) throws {
        let pid = entry.pid ?? store.currentPID
        if let pid, NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            throw ToolFailure(ToolErrorCode.targetNotFocused, "The target app is not frontmost.")
        }
        guard let pid else { return }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        guard let focused = AX.focusedUIElement(of: appElement) else { return }
        if !CFEqual(focused, entry.element) {
            throw ToolFailure(
                ToolErrorCode.targetChanged,
                "Keyboard focus is not on the intended field. Read the screen again."
            )
        }
    }

    /// Verifies the app, window and focused editor are unchanged before each
    /// typing or Return step. Losing focus stops the draft instead of typing
    /// into another field.
    private func verifyDraftFocus(
        targetEntry: ElementStore.Entry?,
        identity: EditorIdentity?,
        startPID: pid_t?
    ) throws {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let startPID, frontPID != startPID {
            throw ToolFailure(ToolErrorCode.targetChanged, "The frontmost app changed while typing.")
        }
        if let currentPID = store.currentPID, frontPID != currentPID {
            throw ToolFailure(ToolErrorCode.targetChanged, "The app from the last read is no longer frontmost.")
        }
        guard let identity else { return }
        let snapshot = currentEditorSnapshot()
        if snapshot.isSecure {
            throw ToolFailure(ToolErrorCode.secureField, "The focused element became a secure field.")
        }
        if let targetEntry, let element = snapshot.element, !CFEqual(element, targetEntry.element) {
            throw ToolFailure(
                ToolErrorCode.targetChanged,
                "Keyboard focus moved away from the intended field. Typing stopped."
            )
        }
        if snapshot.identity != nil, !DraftGuard.identityMatches(intended: identity, current: snapshot.identity) {
            // If the editor moved because the window changed, stop as well.
            throw ToolFailure(
                ToolErrorCode.targetChanged,
                "The intended editor or window changed while typing. Typing stopped."
            )
        }
    }

    // MARK: - Live state and scroll probes

    /// Compact structural snapshot used only for local effect evidence.
    private func stateSignature(_ element: AXUIElement) -> String {
        let role = AX.stringAttribute(element, AX.roleAttr) ?? ""
        return AXSnapshotReader.stateTokens(
            element: element,
            role: role,
            secure: AX.isSecure(role: role, subrole: AX.subrole(of: element)),
            value: AX.copyAttribute(element, AX.valueAttr)
        )
    }

    private func focusedElementMatches(_ entry: ElementStore.Entry) -> Bool {
        let pid = entry.pid ?? store.currentPID
        guard let pid else { return false }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        guard let focused = AX.focusedUIElement(of: appElement) else { return false }
        return CFEqual(focused, entry.element)
    }

    /// Reads the scroller position that corresponds to `direction`: the
    /// element's own scroll bars first, then the nearest descendant scrollers.
    private func scrollPosition(of element: AXUIElement, direction: ScrollDirection) -> Double? {
        let vertical = direction == .up || direction == .down
        let attr = vertical ? AX.verticalScrollBarAttr : AX.horizontalScrollBarAttr
        if let bar = AX.elementAttribute(element, attr),
           let value = AX.doubleAttribute(bar, AX.valueAttr) {
            return value
        }
        let role = AX.stringAttribute(element, AX.roleAttr) ?? ""
        if role == "AXScrollBar", let value = AX.doubleAttribute(element, AX.valueAttr) {
            return value
        }
        let wantedOrientation = vertical ? "AXVerticalOrientation" : "AXHorizontalOrientation"
        var queue: [AXUIElement] = [element]
        var head = 0
        var visited = 0
        var fallback: Double?
        while head < queue.count, visited < 160 {
            let current = queue[head]
            head += 1
            visited += 1
            AXUIElementSetMessagingTimeout(current, AX.messagingTimeout)
            let currentRole = AX.stringAttribute(current, AX.roleAttr) ?? ""
            if currentRole == "AXScrollBar", let value = AX.doubleAttribute(current, AX.valueAttr) {
                let orientation = AX.stringAttribute(current, AX.orientationAttr) ?? ""
                if orientation == wantedOrientation { return value }
                if orientation.isEmpty, fallback == nil { fallback = value }
            }
            if visited < 160 {
                for child in AX.children(of: current).prefix(24) {
                    queue.append(child)
                }
            }
        }
        return fallback
    }

    // MARK: - Helpers

    private func requireTrust() throws {
        guard AX.isTrusted else {
            throw ToolFailure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
    }

    private func validatePoint(x: Double, y: Double) throws {
        let limit = 1_000_000.0
        guard x.isFinite, y.isFinite, abs(x) <= limit, abs(y) <= limit else {
            throw ToolFailure(ToolErrorCode.badArguments, "'x' and 'y' must be screen points.")
        }
    }

    private func resolveEntry(_ target: String) throws -> ElementStore.Entry {
        try requireFrontmostMatchesLastRead()
        guard let entry = store.resolve(target) else {
            throw ToolFailure(ToolErrorCode.targetNotFound, "No element matches \(target). Read the screen again.")
        }
        return entry
    }

    /// Keyboard events go to whatever is frontmost, so only type when the app
    /// from the last read is still frontmost. With no prior read, the current
    /// focus is the best available target.
    private func requireFrontmostMatchesLastRead() throws {
        guard let pid = store.currentPID else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw ToolFailure(ToolErrorCode.targetNotFocused, "The app from the last screen read is not frontmost.")
        }
    }

    private func requireNoSecureInput() throws {
        if InputDriver.isSecureEventInputEnabled {
            throw ToolFailure(ToolErrorCode.secureField, "Secure keyboard entry is active; typing is not allowed.")
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           AX.isTrusted,
           AX.focusedElementIsSecure(pid: pid) {
            throw ToolFailure(ToolErrorCode.secureField, "The focused element is a secure field.")
        }
    }

    private func focusEntry(_ entry: ElementStore.Entry) -> Bool {
        let attrOK = AX.setBool(entry.element, AX.focusedAttr, true)
        let pid = entry.pid ?? store.currentPID ?? AX.pid(of: entry.element) ?? getpid()
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        let appOK = AX.setElement(appElement, AX.focusedUIElementAttr, entry.element)
        if let window = entry.window ?? store.window {
            AXUIElementSetMessagingTimeout(window, AX.messagingTimeout)
            _ = AX.setBool(window, AX.mainAttr, true)
            _ = AX.setBool(window, AX.focusedAttr, true)
            _ = AX.setElement(appElement, AX.focusedWindowAttr, window)
        }
        return attrOK || appOK
    }

    /// Cancellable pause: throws `cancelled` instead of swallowing it.
    private func pause(_ ms: Int) async throws {
        if Task.isCancelled {
            throw ToolFailure(ToolErrorCode.cancelled, "The action was cancelled.")
        }
        guard ms > 0 else { return }
        do {
            try await Task.sleep(for: .milliseconds(ms))
        } catch {
            throw ToolFailure(ToolErrorCode.cancelled, "The action was cancelled.")
        }
        if Task.isCancelled {
            throw ToolFailure(ToolErrorCode.cancelled, "The action was cancelled.")
        }
    }
}
