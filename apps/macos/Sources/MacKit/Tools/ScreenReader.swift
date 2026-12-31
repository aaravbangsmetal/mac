import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct AXCandidate {
    public let element: AXUIElement
    public let axRole: String
    public let role: String
    public let title: String
    public let value: String
    public let frame: CGRect
    public let isSecure: Bool
    public let order: Int
    public let interactive: Bool

    public init(
        element: AXUIElement,
        axRole: String,
        role: String,
        title: String,
        value: String,
        frame: CGRect,
        isSecure: Bool,
        order: Int,
        interactive: Bool
    ) {
        self.element = element
        self.axRole = axRole
        self.role = role
        self.title = title
        self.value = value
        self.frame = frame
        self.isSecure = isSecure
        self.order = order
        self.interactive = interactive
    }
}

public struct AXSnapshot {
    public let appName: String
    public let windowTitle: String
    public let pid: pid_t
    public let window: AXUIElement
    public let windowFrame: CGRect?
    public let candidates: [AXCandidate]
    public let text: String
    public let visitedNodes: Int
    public let truncated: Bool
    public let interactiveCount: Int
    let hasSecureField: Bool
}

/// Breadth-first walk of the Accessibility tree with hard node, depth, element
/// and wall-clock budgets. Collects interactive controls plus a bounded share
/// of visible text, filtering to elements actually on a screen.
@MainActor
public enum AXSnapshotReader {
    public static func snapshot(for target: AXTarget) -> AXSnapshot {
        snapshot(
            appElement: target.appElement,
            window: target.window,
            pid: target.pid,
            appName: target.appName,
            windowTitle: target.windowTitle,
            windowFrame: target.windowFrame
        )
    }

    public static func snapshot(
        appElement: AXUIElement,
        window: AXUIElement,
        pid: pid_t,
        appName: String,
        windowTitle: String,
        windowFrame: CGRect?,
        maxElements: Int = AX.maxElements,
        maxDepth: Int = AX.maxDepth,
        maxNodes: Int = AX.maxNodes,
        budgetMilliseconds: Int = AX.traversalBudgetMilliseconds
    ) -> AXSnapshot {
        _ = appElement
        let start = DispatchTime.now().uptimeNanoseconds
        let budget = UInt64(max(0, budgetMilliseconds)) * 1_000_000
        let desktop = ScreenGeometry.desktopQuartzFrame()
        let visibleBounds = desktop.insetBy(dx: -1, dy: -1)
        let elementLimit = max(1, min(maxElements, AX.maxElements))
        let depthLimit = max(1, min(maxDepth, AX.maxDepth))
        let nodeLimit = max(1, min(maxNodes, AX.maxNodes))

        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        var truncated = false
        var hasSecureField = false
        var interactive: [AXCandidate] = []
        var textCandidates: [AXCandidate] = []
        var texts: [String] = []
        var lastText = ""
        var textElementCount = 0
        var order = 0

        while head < queue.count {
            if visited >= nodeLimit || interactive.count >= elementLimit {
                truncated = true
                break
            }
            if DispatchTime.now().uptimeNanoseconds - start > budget {
                truncated = true
                break
            }

            let (element, depth) = queue[head]
            head += 1
            visited += 1
            // Child elements are separate AX handles; give each one the same
            // short messaging timeout before reading any attribute from it.
            AXUIElementSetMessagingTimeout(element, AX.messagingTimeout)

            let role = AX.stringAttribute(element, AX.roleAttr) ?? ""
            let subrole = role.isEmpty ? nil : AX.stringAttribute(element, AX.subroleAttr)

            if depth < depthLimit {
                let children = AX.children(of: element)
                if children.count > 300 { truncated = true }
                for child in children.prefix(300) {
                    if queue.count >= 4096 {
                        truncated = true
                        break
                    }
                    queue.append((child, depth + 1))
                }
            }
            guard !role.isEmpty else { continue }

            let secure = AX.isSecure(role: role, subrole: subrole)
            if secure { hasSecureField = true }
            let isInteractive = isInteractiveRole(role)
            let isText = isTextRole(role)
            guard isInteractive || isText else { continue }
            guard let frame = AX.frame(of: element),
                  frame.width >= 1,
                  frame.height >= 1,
                  visibleBounds.intersects(frame) else { continue }

            let rawTitle = AX.stringAttribute(element, AX.titleAttr)
            let rawDescription = AX.stringAttribute(element, AX.descriptionAttr)
            let rawPlaceholder = supportsPlaceholder(role) ? AX.stringAttribute(element, AX.placeholderAttr) : nil
            let rawValue = secure ? nil : AX.stringAttribute(element, AX.valueAttr)

            var inlineTitle = inline(rawTitle)
            if inlineTitle.isEmpty { inlineTitle = inline(rawDescription) }
            if inlineTitle.isEmpty { inlineTitle = inline(rawPlaceholder) }
            let inlineValue = secure ? "" : inline(rawValue)
            let blockValue = secure ? "" : block(rawValue)
            let shortRole = AX.shortRole(role: role, subrole: subrole)

            if isInteractive {
                let title = clip(inlineTitle, 200)
                let value = clip(inlineValue, 400)
                if !title.isEmpty || !value.isEmpty {
                    interactive.append(
                        AXCandidate(
                            element: element,
                            axRole: role,
                            role: shortRole,
                            title: title,
                            value: value,
                            frame: frame,
                            isSecure: secure,
                            order: order,
                            interactive: true
                        )
                    )
                    order += 1
                }
            }

            let content = secure ? "" : textContent(role: role, text: blockValue, title: block(rawTitle))
            guard !content.isEmpty else { continue }
            if content != lastText {
                texts.append(content)
                lastText = content
            }
            if isText, textElementCount < 80, content.count <= 160 {
                textCandidates.append(
                    AXCandidate(
                        element: element,
                        axRole: role,
                        role: shortRole,
                        title: clip(inlineTitle.isEmpty ? content : inlineTitle, 160),
                        value: "",
                        frame: frame,
                        isSecure: false,
                        order: order,
                        interactive: false
                    )
                )
                textElementCount += 1
                order += 1
            }
        }

        let combined = (interactive + textCandidates).sorted { $0.order < $1.order }
        let candidates = Array(combined.prefix(elementLimit))
        let text = clipBlock(texts.joined(separator: "\n"), 12_000)
        return AXSnapshot(
            appName: appName,
            windowTitle: windowTitle,
            pid: pid,
            window: window,
            windowFrame: windowFrame,
            candidates: candidates,
            text: text,
            visitedNodes: visited,
            truncated: truncated || combined.count > candidates.count,
            interactiveCount: interactive.count,
            hasSecureField: hasSecureField
        )
    }

    public static func isInteractiveRole(_ role: String) -> Bool {
        switch role {
        case "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
             "AXMenuItem", "AXMenuBarItem", "AXTextField", "AXSecureTextField",
             "AXTextArea", "AXLink", "AXSlider", "AXIncrementor", "AXComboBox",
             "AXDisclosureTriangle", "AXRow", "AXColorWell":
            return true
        default:
            return false
        }
    }

    public static func isTextRole(_ role: String) -> Bool {
        role == "AXStaticText" || role == "AXHeading"
    }

    public static func supportsPlaceholder(_ role: String) -> Bool {
        switch role {
        case "AXTextField", "AXSecureTextField", "AXTextArea", "AXComboBox":
            return true
        default:
            return false
        }
    }

    private static func textContent(role: String, text: String, title: String) -> String {
        switch role {
        case "AXStaticText", "AXHeading":
            return text.isEmpty ? title : text
        case "AXTextField", "AXTextArea", "AXComboBox":
            return text
        default:
            return ""
        }
    }

    static func inline(_ raw: String?) -> String {
        guard let raw else { return "" }
        let parts = raw.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func block(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(min(trimmed.count, 2000))
        var newlineRun = 0
        for character in trimmed {
            if character == "\n" {
                newlineRun += 1
                if newlineRun > 2 { continue }
            } else {
                newlineRun = 0
            }
            result.append(character)
            if result.count >= 2000 { break }
        }
        return result
    }

    static func clip(_ raw: String, _ limit: Int) -> String {
        guard limit > 0, raw.count > limit else { return raw }
        return String(raw.prefix(limit)) + "…"
    }

    static func clipBlock(_ raw: String, _ limit: Int) -> String {
        guard limit > 0, raw.count > limit else { return raw }
        return String(raw.prefix(limit))
    }
}

/// Reads a target window into the protocol shape and fills the `ElementStore`.
/// A failed read always invalidates previous `#N` references.
@MainActor
public final class ScreenReader {
    private let store: ElementStore
    private let exclusions: PrivacyExclusions

    public init(store: ElementStore, exclusions: PrivacyExclusions = PrivacyExclusions()) {
        self.store = store
        self.exclusions = exclusions
    }

    /// True when Accessibility gave us too little visible text to trust as the
    /// whole picture: no elements, no text at all (canvas-like custom drawing),
    /// or a handful of controls with almost no text alongside them.
    public static func needsOCRFallback(elementCount: Int, interactiveCount: Int, textLength: Int) -> Bool {
        if elementCount == 0 { return true }
        if textLength == 0 { return true }
        if textLength < 24 && interactiveCount < 4 { return true }
        if textLength < 80 && interactiveCount == 0 { return true }
        return false
    }

    public func read(app: String?, title: String?, generation: UInt64 = 0) async -> ToolResult {
        guard AX.isTrusted else {
            store.invalidate()
            return ToolResults.failure(
                ToolErrorCode.accessibilityDenied,
                "Accessibility permission is off. Allow Mac in System Settings › Privacy & Security › Accessibility."
            )
        }
        if InputDriver.isSecureEventInputEnabled {
            store.invalidate()
            return ToolResults.failure(
                ToolErrorCode.secureField,
                "Secure keyboard entry is active; the screen cannot be read right now."
            )
        }

        let target: AXTarget
        do {
            target = try AXWindowResolver.resolve(app: app, title: title)
        } catch let failure as ToolFailure {
            store.invalidate()
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            store.invalidate()
            return ToolResults.failure(ToolErrorCode.failed, "The screen could not be read.")
        }
        if exclusions.isExcluded(appName: target.appName, bundleID: target.app.bundleIdentifier) {
            store.invalidate()
            return ToolResults.failure(
                ToolErrorCode.targetExcluded,
                "That app is excluded from observation. Nothing was read or captured."
            )
        }

        let snapshot = AXSnapshotReader.snapshot(for: target)
        var ocrLines: [PerceptionOCRLine] = []
        if !snapshot.hasSecureField,
           Self.needsOCRFallback(
               elementCount: snapshot.candidates.count,
               interactiveCount: snapshot.interactiveCount,
               textLength: snapshot.text.count
           ),
           let capture = await ScreenCapture.captureWindow(target, exclusions: exclusions) {
            ocrLines = await OCRBridge.recognize(in: capture.image, imageFrame: capture.frame)
        }
        let focused = snapshot.candidates.contains { !$0.isSecure }
            ? AX.focusedUIElement(of: target.appElement)
            : nil
        return result(for: snapshot, focused: focused, ocrLines: ocrLines, generation: generation)
    }

    private func result(
        for snapshot: AXSnapshot,
        focused: AXUIElement?,
        ocrLines: [PerceptionOCRLine],
        generation: UInt64
    ) -> ToolResult {
        let entries = snapshot.candidates.enumerated().map { index, candidate in
            ElementStore.Entry(
                id: index + 1,
                element: candidate.element,
                role: candidate.role,
                axRole: candidate.axRole,
                title: candidate.title,
                value: candidate.value,
                frame: candidate.frame,
                isSecure: candidate.isSecure,
                window: snapshot.window,
                pid: snapshot.pid
            )
        }
        let elements: [[String: Any]] = snapshot.candidates.enumerated().map { index, candidate in
            [
                "id": index + 1,
                "role": candidate.role,
                "title": candidate.title,
                "value": candidate.value,
                "x": Int(candidate.frame.origin.x.rounded()),
                "y": Int(candidate.frame.origin.y.rounded()),
                "w": Int(candidate.frame.width.rounded()),
                "h": Int(candidate.frame.height.rounded()),
            ]
        }

        store.replace(
            entries: entries,
            pid: snapshot.pid,
            appName: snapshot.appName,
            windowTitle: snapshot.windowTitle,
            window: snapshot.window,
            generation: generation
        )
        let focusedID = focused.flatMap { element in
            entries.first { !$0.isSecure && CFEqual($0.element, element) }?.id
        }
        let text = Self.perceivedText(
            ax: snapshot.text, focusedID: focusedID, ocrLines: snapshot.hasSecureField ? [] : ocrLines
        )
        return ToolResults.success([
            "app": snapshot.appName,
            "title": snapshot.windowTitle,
            "elements": elements,
            "text": text,
        ])
    }

    package static func perceivedText(ax: String, focusedID: Int?, ocrLines: [PerceptionOCRLine]) -> String {
        var sections: [String] = []
        if let focusedID {
            sections.append("Focused element: \(ElementReference.format(focusedID))")
        }
        let ocr = OCRBridge.screenText(from: ocrLines)
        if !ocr.isEmpty {
            sections.append(ocr)
        }
        if !ax.isEmpty {
            sections.append(ScreenMemoryRedactor.redact(ax))
        }
        return AXSnapshotReader.clipBlock(sections.joined(separator: "\n"), 12_000)
    }

    /// Lightweight text used by `wait` for `expect_text` polling. Does not
    /// touch the element store. Returns nil when the screen cannot be
    /// observed (no permission, secure input active or excluded target).
    public func waitText() async -> String? {
        if InputDriver.isSecureEventInputEnabled { return nil }
        let front = AppResolver.frontmostOtherApp()
        if let front, exclusions.isExcluded(appName: front.localizedName, bundleID: front.bundleIdentifier) {
            return nil
        }
        guard AX.isTrusted || CGPreflightScreenCaptureAccess() else { return nil }
        return await quickText()
    }

    public func quickText() async -> String {
        if InputDriver.isSecureEventInputEnabled { return "" }
        if AX.isTrusted, let front = AppResolver.frontmostOtherApp() {
            if exclusions.isExcluded(appName: front.localizedName, bundleID: front.bundleIdentifier) {
                return ""
            }
            let appElement = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
            if let window = AX.focusedWindow(of: appElement) {
                AXUIElementSetMessagingTimeout(window, AX.messagingTimeout)
                let snapshot = AXSnapshotReader.snapshot(
                    appElement: appElement,
                    window: window,
                    pid: front.processIdentifier,
                    appName: front.localizedName ?? "",
                    windowTitle: AX.title(of: window),
                    windowFrame: AX.frame(of: window),
                    maxElements: 30,
                    maxDepth: 8,
                    maxNodes: 400,
                    budgetMilliseconds: 700
                )
                if !Self.needsOCRFallback(
                    elementCount: snapshot.candidates.count,
                    interactiveCount: snapshot.interactiveCount,
                    textLength: snapshot.text.count
                ) {
                    return snapshot.text
                }
                if CGPreflightScreenCaptureAccess(),
                   case .success(let captured) = await ScreenCapture.capture(
                    region: snapshot.windowFrame,
                    promptIfDenied: false,
                    exclusions: exclusions
                   ) {
                    let recognized = await OCR.recognizeText(in: captured.image, fast: true)
                    return Self.mergeText(ax: snapshot.text, ocr: recognized)
                }
                return snapshot.text
            }
        }
        if let front = AppResolver.frontmostOtherApp(),
           exclusions.isExcluded(appName: front.localizedName, bundleID: front.bundleIdentifier) {
            return ""
        }
        if CGPreflightScreenCaptureAccess(),
           case .success(let captured) = await ScreenCapture.capture(
            region: nil,
            promptIfDenied: false,
            exclusions: exclusions
           ) {
            return await OCR.recognizeText(in: captured.image, fast: true)
        }
        return ""
    }

    // MARK: - Wait probes

    /// Focused element metadata for the `focused` wait condition. Returns nil
    /// when Accessibility cannot read the focused element.
    public func waitFocused() async -> WaitFocusedObservation? {
        guard AX.isTrusted, !InputDriver.isSecureEventInputEnabled else { return nil }
        guard let front = AppResolver.frontmostOtherApp() else { return nil }
        if exclusions.isExcluded(appName: front.localizedName, bundleID: front.bundleIdentifier) {
            return nil
        }
        let appElement = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, AX.messagingTimeout)
        guard let focused = AX.focusedUIElement(of: appElement) else { return nil }
        AXUIElementSetMessagingTimeout(focused, AX.messagingTimeout)
        let role = AX.stringAttribute(focused, AX.roleAttr) ?? ""
        let subrole = AX.stringAttribute(focused, AX.subroleAttr)
        let title = AX.stringAttribute(focused, AX.titleAttr)
            ?? AX.stringAttribute(focused, AX.descriptionAttr)
            ?? ""
        let identifier = AX.stringAttribute(focused, AX.identifierAttr) ?? ""
        let windowTitle: String
        if let window = AX.focusedWindow(of: appElement) {
            windowTitle = AX.title(of: window)
        } else {
            windowTitle = ""
        }
        return WaitFocusedObservation(
            role: role,
            shortRole: AX.shortRole(role: role, subrole: subrole),
            title: title,
            identifier: identifier,
            windowTitle: windowTitle,
            pid: front.processIdentifier
        )
    }

    /// Reads the current string value of a `#N` field for `field_state`.
    /// Returns nil for a missing reference, a secure field or an unreadable
    /// value.
    public func waitFieldValue(target: String) -> String? {
        guard let entry = store.resolve(target), !entry.isSecure else { return nil }
        if InputDriver.isSecureEventInputEnabled { return nil }
        return AX.stringAttribute(entry.element, AX.valueAttr)
    }

    static func mergeText(ax: String, ocr: String) -> String {
        let axText = ax.trimmingCharacters(in: .whitespacesAndNewlines)
        let ocrText = ocr.trimmingCharacters(in: .whitespacesAndNewlines)
        if ocrText.isEmpty { return axText }
        if axText.isEmpty { return ocrText }
        if ocrText.range(of: axText, options: [.caseInsensitive]) != nil {
            return ocrText
        }
        if axText.range(of: ocrText, options: [.caseInsensitive]) != nil {
            return axText
        }
        return axText + "\n" + ocrText
    }
}
