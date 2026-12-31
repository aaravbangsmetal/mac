import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import MacKit

/// Deterministic checks for the tool layer's pure helpers. Nothing here needs
/// Accessibility or Screen Recording permission.
enum ToolsChecks {
    @MainActor
    static func register() {
        check("tools.keyChordParsing") {
            try await keyChordChecks()
        }
        check("tools.elementReferenceParsing") {
            try await elementReferenceChecks()
        }
        check("tools.elementStoreInvalidation") {
            try await elementStoreChecks()
        }
        check("tools.outputCapper") {
            try await outputCapperChecks()
        }
        check("tools.screenGeometry") {
            try await screenGeometryChecks()
        }
        check("tools.rolesAndSecurity") {
            try await roleChecks()
        }
        check("tools.screenReadPerception") {
            try screenReadPerceptionChecks()
        }
        check("tools.waitClampMath") {
            try await waitClampChecks()
        }
        check("tools.shellRunnerEcho") {
            let result = await ShellRunner.run(command: "echo hello")
            try await shellChecks(result)
        }
        check("tools.clipboardRoundtrip") {
            try await clipboardChecks()
        }
        check("tools.registryArgumentValidation") {
            try await registryValidationChecks()
        }
        check("tools.mcpConfigurationParsing") {
            try await mcpConfigurationChecks()
        }
        check("tools.skillsFormatting") {
            try await skillsFormattingChecks()
        }
        check("tools.browserErrorMapping") {
            try await browserErrorMappingChecks()
        }
        check("tools.mcpErrorMapping") {
            try await mcpErrorMappingChecks()
        }
        check("tools.browserSnapshotUnavailable") {
            try await browserSnapshotUnavailableChecks()
        }
    }

    // MARK: - Key chords

    @MainActor
    private static func requireChord(_ raw: String) throws -> KeyChord {
        guard let chord = KeyChordParser.parse(raw) else {
            throw CheckFailure("failed to parse key chord \(raw)")
        }
        return chord
    }

    @MainActor
    private static func keyChordChecks() async throws {
        let chord = try requireChord("cmd+s")
        try expectEqual(chord.keyCode, CGKeyCode(kVK_ANSI_S), "cmd+s key code")
        try expect(chord.modifiers.contains(.command), "cmd+s carries command")
        try expect(!chord.modifiers.contains(.shift), "cmd+s has no shift")

        let shifted = try requireChord("cmd+shift+k")
        try expectEqual(shifted.keyCode, CGKeyCode(kVK_ANSI_K), "cmd+shift+k key code")
        try expectEqual(shifted.modifiers, [.command, .shift], "cmd+shift+k modifiers")

        let upper = try requireChord("CMD+S")
        try expectEqual(
            upper,
            KeyChord(keyCode: CGKeyCode(kVK_ANSI_S), modifiers: .command),
            "parsing is case-insensitive"
        )

        let namedKeys: [(String, Int)] = [
            ("return", 36), ("enter", 36), ("tab", 48), ("space", 49),
            ("delete", 51), ("backspace", 51), ("escape", 53),
            ("left", 123), ("right", 124), ("down", 125), ("up", 126),
        ]
        for (name, code) in namedKeys {
            let named = try requireChord(name)
            try expectEqual(Int(named.keyCode), code, "\(name) key code")
            try expect(named.modifiers.isEmpty, "\(name) has no modifiers")
        }

        let optionLeft = try requireChord("opt+left")
        try expectEqual(optionLeft.keyCode, 123, "opt+left key code")
        try expect(optionLeft.modifiers.contains(.option), "opt+left carries option")

        let ctrlAltDelete = try requireChord("ctrl+alt+delete")
        try expectEqual(ctrlAltDelete.modifiers, [.control, .option], "ctrl+alt+delete modifiers")
        try expectEqual(ctrlAltDelete.keyCode, 51, "ctrl+alt+delete key code")

        let plus = try requireChord("cmd+plus")
        try expectEqual(plus.keyCode, CGKeyCode(kVK_ANSI_Equal), "cmd+plus key code")

        let digit = try requireChord("cmd+1")
        try expectEqual(digit.keyCode, CGKeyCode(kVK_ANSI_1), "cmd+1 key code")
        let zero = try requireChord("cmd+0")
        try expectEqual(zero.keyCode, CGKeyCode(kVK_ANSI_0), "cmd+0 key code")

        for invalid in ["", "cmd+", "cmd+shift", "cmd+a+b", "notakey", "cmd+nope"] {
            try expect(KeyChordParser.parse(invalid) == nil, "expected nil for \(invalid)")
        }

        let allModifiers: KeyModifiers = [.command, .shift, .option, .control]
        let flags = allModifiers.cgFlags
        try expect(flags.contains(.maskCommand), "command flag")
        try expect(flags.contains(.maskShift), "shift flag")
        try expect(flags.contains(.maskAlternate), "option flag")
        try expect(flags.contains(.maskControl), "control flag")

        let text = String(repeating: "a", count: 19) + "😀" + String(repeating: "b", count: 25)
        let chunks = TextChunker.chunks(text)
        try expect(!chunks.isEmpty, "chunks are not empty")
        try expectEqual(chunks.joined(), text, "chunks round-trip the original text")
        for chunk in chunks {
            try expect(chunk.utf16.count <= TextChunker.chunkLimit, "chunk stays within the UTF-16 limit")
            try expect(!chunk.contains("\u{FFFD}"), "chunk does not split a surrogate pair")
        }
    }

    // MARK: - Element references

    @MainActor
    private static func elementReferenceChecks() async throws {
        let valid: [(String, Int)] = [
            ("#1", 1), ("#12", 12), ("#250", 250), ("#100000", 100_000),
            (" #3 ", 3), ("#001", 1),
        ]
        for (raw, expected) in valid {
            try expectEqual(ElementReference.parse(raw), expected, "parse \(raw)")
        }
        let invalid = ["", "#", "1", "#0", "#-1", "#abc", "#1.5", "#100001", "#١", "##1", "cmd+1"]
        for raw in invalid {
            try expect(ElementReference.parse(raw) == nil, "expected nil for \(raw)")
        }
        try expectEqual(ElementReference.format(7), "#7", "format reference")
        try expectEqual(ElementReference.format(1), "#1", "format first reference")
    }

    // MARK: - Element store

    @MainActor
    private static func elementStoreChecks() async throws {
        let store = ElementStore()
        try expect(store.isEmpty, "new store is empty")
        try expect(!store.isPopulated, "new store is not populated")
        try expect(store.currentPID == nil, "new store has no pid")
        try expect(store.resolve("#1") == nil, "new store resolves nothing")

        let system = AXUIElementCreateSystemWide()
        let first = ElementStore.Entry(
            id: 42,
            element: system,
            role: "button",
            axRole: "AXButton",
            title: "Send",
            value: "",
            frame: CGRect(x: 10, y: 20, width: 80, height: 24),
            isSecure: false,
            window: nil
        )
        let second = ElementStore.Entry(
            id: 77,
            element: system,
            role: "text field",
            axRole: "AXTextField",
            title: "Search",
            value: "cats",
            frame: CGRect(x: 200, y: 40, width: 300, height: 28),
            isSecure: false,
            window: nil
        )
        store.replace(
            entries: [first, second],
            pid: 4242,
            appName: "TestApp",
            windowTitle: "Example",
            window: nil
        )
        try expect(store.isPopulated, "populated after replace")
        try expectEqual(store.count, 2, "entry count")
        try expectEqual(store.resolve("#1")?.title, "Send", "first entry resolves")
        try expectEqual(store.resolve("#2")?.title, "Search", "second entry resolves")
        try expectEqual(store.resolve("#2")?.id, 2, "ids are reindexed sequentially")
        try expectEqual(store.resolve("#1")?.pid, Optional(pid_t(4242)), "entry carries the owning pid")
        try expectEqual(store.currentPID, Optional(pid_t(4242)), "store pid")
        try expectEqual(store.appName, "TestApp", "store app name")
        try expectEqual(store.windowTitle, "Example", "store window title")
        try expect(store.resolve("#3") == nil, "missing id does not resolve")
        try expect(store.resolve("1") == nil, "reference needs the # prefix")

        let many = (0..<(ElementStore.maxEntries + 15)).map { index in
            ElementStore.Entry(
                id: index + 10,
                element: system,
                role: "button",
                axRole: "AXButton",
                title: "Item \(index)",
                value: "",
                frame: CGRect(x: 0, y: 0, width: 10, height: 10),
                isSecure: false,
                window: nil
            )
        }
        store.replace(entries: many, pid: 99, appName: "Many", windowTitle: "Window", window: nil)
        try expectEqual(store.count, ElementStore.maxEntries, "entries are capped")
        try expectEqual(store.resolve("#250")?.id, 250, "last capped id resolves")
        try expect(store.resolve("#251") == nil, "entries past the cap are dropped")

        store.invalidate()
        try expect(store.isEmpty, "store is empty after invalidate")
        try expect(!store.isPopulated, "store is not populated after invalidate")
        try expect(store.currentPID == nil, "pid is cleared after invalidate")
        try expect(store.resolve("#1") == nil, "references are invalid after invalidate")
        try expect(store.resolve("#250") == nil, "all references are invalid after invalidate")
        try expect(store.appName == nil && store.windowTitle == nil, "metadata is cleared")
    }

    // MARK: - Output capping

    @MainActor
    private static func outputCapperChecks() async throws {
        let short = "hello world"
        try expectEqual(OutputCapper.cap(short, limit: 100), short, "short text is unchanged")

        let long = String(repeating: "a", count: 1000)
        let capped = OutputCapper.cap(long, limit: 100)
        try expect(capped.count <= 100, "capped text respects the limit")
        try expect(capped.contains(OutputCapper.marker), "capped text carries the marker")
        let expected = String(repeating: "a", count: 43) + OutputCapper.marker + String(repeating: "a", count: 44)
        try expectEqual(capped, expected, "head and tail are kept around the marker")

        let multibyte = String(repeating: "é", count: 500) + "tail"
        let cappedUTF8 = OutputCapper.cap(multibyte, limit: 101)
        try expect(cappedUTF8.contains(OutputCapper.marker), "multibyte text is capped")
        try expect(!cappedUTF8.contains("\u{FFFD}"), "multibyte text is never cut inside a character")
        try expect(cappedUTF8.hasPrefix(String(repeating: "é", count: 20)), "multibyte head")
        try expect(cappedUTF8.hasSuffix("tail"), "multibyte tail")

        var buffer = BoundedOutputBuffer(limit: 64)
        buffer.append(Data("hello ".utf8))
        buffer.append(Data("world".utf8))
        try expect(!buffer.isTruncated, "small stream is not truncated")
        try expectEqual(buffer.finalize(), "hello world", "streamed output accumulates")
        try expectEqual(buffer.totalBytes, 11, "streamed byte count")
    }

    // MARK: - Screen geometry

    @MainActor
    private static func screenGeometryChecks() async throws {
        let desktop = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let quartz = CGRect(x: 10, y: 20, width: 80, height: 24)
        let appKit = ScreenGeometry.appKitRect(fromQuartz: quartz, desktop: desktop)
        try expectEqual(appKit, CGRect(x: 10, y: 856, width: 80, height: 24), "quartz to AppKit")
        try expectEqual(ScreenGeometry.quartzRect(fromAppKit: appKit, desktop: desktop), quartz, "AppKit to quartz")
        let point = ScreenGeometry.quartzPoint(fromAppKit: CGPoint(x: 100, y: 850), desktop: desktop)
        try expectEqual(point, CGPoint(x: 100, y: 50), "point conversion")

        let wideDesktop = CGRect(x: -1280, y: 0, width: 2720, height: 900)
        let offset = CGRect(x: -1000, y: 10, width: 200, height: 100)
        let offsetAppKit = ScreenGeometry.appKitRect(fromQuartz: offset, desktop: wideDesktop)
        try expectEqual(offsetAppKit, CGRect(x: -1000, y: 790, width: 200, height: 100), "negative origin conversion")
        try expectEqual(ScreenGeometry.quartzRect(fromAppKit: offsetAppKit, desktop: wideDesktop), offset, "negative origin round-trip")

        let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let current = CGRect(x: 100, y: 100, width: 800, height: 600)
        try expect(ScreenGeometry.targetFrame(for: .left, visibleFrame: visible, currentFrame: current) == CGRect(x: 0, y: 25, width: 720, height: 875), "left half")
        try expect(ScreenGeometry.targetFrame(for: .right, visibleFrame: visible, currentFrame: current) == CGRect(x: 720, y: 25, width: 720, height: 875), "right half")
        try expect(ScreenGeometry.targetFrame(for: .top, visibleFrame: visible, currentFrame: current) == CGRect(x: 0, y: 25, width: 1440, height: 437), "top half")
        try expect(ScreenGeometry.targetFrame(for: .bottom, visibleFrame: visible, currentFrame: current) == CGRect(x: 0, y: 463, width: 1440, height: 437), "bottom half")
        try expect(ScreenGeometry.targetFrame(for: .maximize, visibleFrame: visible, currentFrame: current) == visible, "maximize")
        try expect(ScreenGeometry.targetFrame(for: .center, visibleFrame: visible, currentFrame: current) == CGRect(x: 320, y: 162, width: 800, height: 600), "center")
        try expect(ScreenGeometry.targetFrame(for: .minimize, visibleFrame: visible, currentFrame: current) == nil, "minimize has no frame")
        try expect(ScreenGeometry.targetFrame(for: .fullscreen, visibleFrame: visible, currentFrame: current) == nil, "fullscreen has no frame")

        let imageSize = CGSize(width: 2880, height: 1800)
        try expect(ScreenGeometry.cropRectInPixels(region: nil, displayFrame: desktop, imageSize: imageSize) == CGRect(x: 0, y: 0, width: 2880, height: 1800), "full image crop")
        try expect(ScreenGeometry.cropRectInPixels(region: CGRect(x: 100, y: 200, width: 300, height: 150), displayFrame: desktop, imageSize: imageSize) == CGRect(x: 200, y: 400, width: 600, height: 300), "2x crop")
        try expect(ScreenGeometry.cropRectInPixels(region: CGRect(x: 1300, y: 800, width: 300, height: 300), displayFrame: desktop, imageSize: imageSize) == CGRect(x: 2600, y: 1600, width: 280, height: 200), "clipped crop")
        try expect(ScreenGeometry.cropRectInPixels(region: CGRect(x: 2000, y: 2000, width: 100, height: 100), displayFrame: desktop, imageSize: imageSize) == nil, "off-display crop")

        let secondDisplay = CGRect(x: -1280, y: 0, width: 1280, height: 800)
        try expect(ScreenGeometry.cropRectInPixels(region: CGRect(x: -1180, y: 100, width: 200, height: 100), displayFrame: secondDisplay, imageSize: CGSize(width: 2560, height: 1600)) == CGRect(x: 200, y: 200, width: 400, height: 200), "second display crop")
    }

    // MARK: - Roles and security

    @MainActor
    private static func roleChecks() async throws {
        try expect(AX.isSecure(role: "AXSecureTextField", subrole: nil), "secure text field role")
        try expect(AX.isSecure(role: "AXTextField", subrole: "AXSecureTextField"), "secure text field subrole")
        try expect(!AX.isSecure(role: "AXTextField", subrole: "AXSearchField"), "search field is not secure")
        try expect(!AX.isSecure(role: "AXButton", subrole: nil), "button is not secure")

        try expectEqual(AX.shortRole(role: "AXButton", subrole: nil), "button", "button role")
        try expectEqual(AX.shortRole(role: "AXTextField", subrole: nil), "text field", "text field role")
        try expectEqual(AX.shortRole(role: "AXTextField", subrole: "AXSecureTextField"), "secure", "secure text field role name")
        try expectEqual(AX.shortRole(role: "AXSecureTextField", subrole: nil), "secure", "secure role name")
        try expectEqual(AX.shortRole(role: "AXCheckBox", subrole: nil), "checkbox", "checkbox role")
        try expectEqual(AX.shortRole(role: "AXLink", subrole: nil), "link", "link role")
        try expectEqual(AX.shortRole(role: "AXPopUpButton", subrole: nil), "popup", "popup role")
        try expectEqual(AX.shortRole(role: "AXRow", subrole: nil), "row", "row role")
        try expectEqual(AX.shortRole(role: "AXMenuItem", subrole: nil), "menu item", "menu item role")
        try expectEqual(AX.shortRole(role: "AXSlider", subrole: nil), "slider", "slider role")
        try expectEqual(AX.shortRole(role: "AXStaticText", subrole: nil), "text", "static text role")

        try expect(AXSnapshotReader.isInteractiveRole("AXButton"), "button is interactive")
        try expect(AXSnapshotReader.isInteractiveRole("AXTextField"), "text field is interactive")
        try expect(!AXSnapshotReader.isInteractiveRole("AXStaticText"), "static text is not interactive")

        try expect(ScreenReader.needsOCRFallback(elementCount: 0, interactiveCount: 0, textLength: 0), "empty tree needs OCR")
        try expect(ScreenReader.needsOCRFallback(elementCount: 4, interactiveCount: 3, textLength: 0), "canvas-like tree needs OCR")
        try expect(ScreenReader.needsOCRFallback(elementCount: 2, interactiveCount: 1, textLength: 8), "sparse tree needs OCR")
        try expect(!ScreenReader.needsOCRFallback(elementCount: 30, interactiveCount: 10, textLength: 900), "rich tree does not need OCR")
    }

    @MainActor
    private static func screenReadPerceptionChecks() throws {
        let first = PerceptionOCRLine(text: "Canvas", x: -80, y: 30, w: 42, h: 12, confidence: 0.9)
        let second = PerceptionOCRLine(text: "Token: sampleCredential", x: -80, y: 50, w: 220, h: 12, confidence: 0.9)
        let text = ScreenReader.perceivedText(ax: "AX label", focusedID: 2, ocrLines: [second, first])
        try expectEqual(text, """
            Focused element: #2
            OCR text (global screen points):
            @ -80,30 42x12: Canvas
            @ -80,50 220x12: Token: [redacted]
            AX label
            """, "focus refers to an existing AX ID and OCR uses unnumbered boxes")

        let split = [
            PerceptionOCRLine(text: "Password:", x: 0, y: 10, w: 50, h: 12, confidence: 0.9),
            PerceptionOCRLine(text: "sampleCredential", x: 70, y: 10, w: 100, h: 12, confidence: 0.9),
        ]
        let sanitized = ScreenReader.perceivedText(ax: "", focusedID: nil, ocrLines: split)
        try expectEqual(sanitized, "OCR text:\nPassword: [redacted]", "split credentials are sanitized before box formatting")

        let many = (0..<100).map {
            PerceptionOCRLine(text: "Line \($0)", x: 0, y: Double($0 * 15), w: 100, h: 12, confidence: 0.9)
        }
        let boxed = ScreenReader.perceivedText(ax: "", focusedID: nil, ocrLines: many)
        try expectEqual(boxed.split(separator: "\n").count, 81, "OCR boxes have a fixed row limit")
        try expectEqual(ScreenReader.perceivedText(ax: "AX only", focusedID: nil, ocrLines: []), "AX only",
                        "empty OCR and missing focus leave ordinary text intact")

        let multibyte = ScreenReader.perceivedText(
            ax: String(repeating: "画", count: 13_000), focusedID: nil, ocrLines: []
        )
        try expectEqual(multibyte.count, 12_000, "text stays within the existing native result limit")
    }

    // MARK: - Wait clamps

    @MainActor
    private static func waitClampChecks() async throws {
        try expectEqual(WaitLimits.clampInitialMs(-50), 0, "negative initial ms")
        try expectEqual(WaitLimits.clampInitialMs(0), 0, "zero initial ms")
        try expectEqual(WaitLimits.clampInitialMs(250), 250, "initial ms in range")
        try expectEqual(WaitLimits.clampInitialMs(10_000), 10_000, "initial ms at cap")
        try expectEqual(WaitLimits.clampInitialMs(25_000), 10_000, "initial ms above cap")
        try expectEqual(WaitLimits.clampInitialMs(.nan), 0, "non-finite initial ms")

        try expectEqual(WaitLimits.defaultPollMs, 3_000, "default poll timeout")
        try expectEqual(WaitLimits.clampTimeoutMs(nil), 3_000, "nil timeout uses default")
        try expectEqual(WaitLimits.clampTimeoutMs(0), 0, "zero timeout")
        try expectEqual(WaitLimits.clampTimeoutMs(1_500), 1_500, "timeout in range")
        try expectEqual(WaitLimits.clampTimeoutMs(15_000), 15_000, "timeout at cap")
        try expectEqual(WaitLimits.clampTimeoutMs(60_000), 15_000, "timeout above cap")
        try expectEqual(WaitLimits.clampTimeoutMs(-5), 0, "negative timeout")
        try expectEqual(WaitLimits.clampTimeoutMs(.infinity), 3_000, "non-finite timeout uses default")

        try expectEqual(WaitLimits.totalWaited(initialMs: 500, pollMs: 1_200), 1_700, "total waited adds both phases")
        try expectEqual(WaitLimits.pollIntervalMs, 200, "poll interval")
    }

    // MARK: - Shell

    @MainActor
    private static func shellChecks(_ result: ShellResult) async throws {
        try expect(!result.launchFailed, "shell launched")
        try expect(!result.timedOut, "echo did not time out")
        try expectEqual(result.exitCode, 0, "echo exit code")
        try expect(result.output.contains("hello"), "echo output")
        try expect(result.output == "hello\n" || result.output == "hello", "echo output is just hello")

        try expectEqual(ShellRunner.clampedTimeout(milliseconds: nil), 15, "default shell timeout")
        try expectEqual(ShellRunner.clampedTimeout(milliseconds: 100_000), 60, "maximum shell timeout")
        try expect(abs(ShellRunner.clampedTimeout(milliseconds: 500) - 0.5) < 0.0001, "half-second timeout")
        try expect(abs(ShellRunner.clampedTimeout(milliseconds: 0) - 0.001) < 0.000001, "minimum shell timeout")
        try expect(abs(ShellRunner.clampedTimeout(milliseconds: -50) - 0.001) < 0.000001, "negative shell timeout clamps to minimum")

        let combined = await ShellRunner.run(command: "echo out; echo err >&2; exit 3")
        try expectEqual(combined.exitCode, 3, "exit code is propagated")
        try expect(!combined.timedOut, "non-timeout command")
        try expect(combined.output.contains("out"), "stdout is captured")
        try expect(combined.output.contains("err"), "stderr is captured")
    }

    // MARK: - Clipboard

    @MainActor
    private static func clipboardChecks() async throws {
        let pasteboard = NSPasteboard.general
        let previous = pasteboard.string(forType: .string)
        let value = "mac-tools-check-\(UUID().uuidString)"

        func restore() {
            if let previous {
                _ = ClipboardTool.set(previous)
            } else {
                NSPasteboard.general.clearContents()
            }
        }

        do {
            let setResult = ClipboardTool.set(value)
            try expect(setResult.ok, "clipboard_set succeeds")
            try expectEqual(setResult.output["set"] as? Bool, true, "clipboard_set output")

            let getResult = ClipboardTool.get()
            try expect(getResult.ok, "clipboard_get succeeds")
            try expectEqual(getResult.output["text"] as? String, value, "clipboard round-trip")
        } catch {
            restore()
            throw error
        }
        restore()
    }

    // MARK: - Registry validation

    @MainActor
    private static func registryValidationChecks() async throws {
        let registry = ToolRegistry()

        let unknown = await registry.execute(name: "definitely_not_a_tool", arguments: [:])
        try expect(!unknown.ok, "unknown tool fails")
        try expectEqual(unknown.error, "unknown_tool", "unknown tool code")

        let invalidCalls: [(String, [String: Any])] = [
            ("screen_read", ["app": 123]),
            ("screen_shot", ["region": ["x": 0, "y": 0, "w": -1, "h": 10]]),
            ("app_open", [:]),
            ("open_url", ["url": "ftp://example.com"]),
            ("window_focus", ["app": 5]),
            ("wait", [:]),
            ("cursor_point", ["x": 1]),
            ("draw_text", [:]),
            ("draw_mark", ["shape": "triangle"]),
            ("clipboard_set", [:]),
            ("shell_run", [:]),
            ("screen_recall", [:]),
            ("screen_recall", ["query": ""]),
            ("screen_recall", ["query": "   "]),
            ("screen_recall", ["query": 7]),
            ("screen_zoom", [:]),
            ("screen_zoom", ["x": 0, "y": 0, "w": -1, "h": 10]),
            ("screen_zoom", ["x": 0, "y": 0, "w": 10, "h": 10, "zoom": 5]),
            ("screen_zoom", ["x": 0, "y": 0, "w": 10, "h": 10, "zoom": 1.5]),
            ("screen_zoom", ["x": 0, "y": 0, "w": 10, "h": 10, "zoom": "2"]),
            ("browser_click", [:]),
            ("browser_click", ["ref": 0]),
            ("browser_click", ["ref": "1"]),
            ("browser_focus", [:]),
            ("browser_focus", ["ref": 1.5]),
            ("browser_type", [:]),
            ("browser_type", ["text": "hello", "ref": 0]),
            ("browser_type", ["text": "hello", "replace": "yes"]),
            ("browser_select", ["ref": 1]),
            ("browser_select", ["option": "x"]),
            ("browser_scroll", ["dy": "down"]),
            ("browser_wait", [:]),
            ("browser_wait", ["timeout_ms": 0, "expect_text": "Done"]),
            ("browser_wait", ["timeout_ms": 20000, "expect_text": "Done"]),
            ("browser_wait", ["timeout_ms": "soon", "expect_text": "Done"]),
            ("browser_wait", ["expect_text": 5]),
            ("browser_wait", ["expect_text": ""]),
            ("browser_wait", ["gone_text": ""]),
            ("browser_wait", ["expect_url_contains": ""]),
            ("browser_wait", ["stable_ms": -1]),
            ("browser_wait", ["stable_ms": 20000]),
            ("browser_tab_select", [:]),
            ("browser_tab_select", ["title": ""]),
            ("browser_tab_select", ["title": "Example", "app": 5]),
            ("mcp_call", [:]),
            ("mcp_call", ["server": "calendar"]),
            ("mcp_call", ["tool": "ping"]),
            ("mcp_call", ["server": "calendar", "tool": "ping", "arguments": "nope"]),
        ]
        for (name, arguments) in invalidCalls {
            let result = await registry.execute(name: name, arguments: arguments)
            try expect(!result.ok, "\(name) rejects invalid arguments")
            try expectEqual(result.error, "bad_arguments", "\(name) error code")
        }
    }

    // MARK: - MCP configuration

    @MainActor
    private static func expectMCPConfigError(_ data: Data, _ message: String) throws {
        do {
            _ = try MCPConfiguration.parse(data: data)
            throw CheckFailure("\(message): expected parsing to fail")
        } catch is MCPConfigurationError {
            // expected
        }
    }

    @MainActor
    private static func mcpConfigurationChecks() async throws {
        let valid = Data("""
        {"servers": {
          "calendar": {"command": "/usr/bin/calendar-mcp", "args": ["--stdio", "--safe"], "env": {"TZ": "UTC", "EMPTY": ""}},
          "notes": {"command": "notes-mcp"}
        }}
        """.utf8)
        let config = try MCPConfiguration.parse(data: valid)
        try expectEqual(config.servers.count, 2, "two configured servers")
        let calendar = try require(config.server(named: "calendar"), "calendar server")
        try expectEqual(calendar.name, "calendar", "server name")
        try expectEqual(calendar.command, "/usr/bin/calendar-mcp", "server command")
        try expectEqual(calendar.arguments, ["--stdio", "--safe"], "server args")
        try expectEqual(calendar.environment, ["TZ": "UTC", "EMPTY": ""], "server env")
        let notes = try require(config.server(named: "notes"), "notes server")
        try expect(notes.arguments.isEmpty, "missing args default to empty")
        try expect(notes.environment.isEmpty, "missing env defaults to empty")
        try expect(config.server(named: "missing") == nil, "unknown server is absent")
        try expect(config.server(named: "Calendar") == nil, "server lookup is case-sensitive")

        let invalidInputs: [(String, String)] = [
            ("not json", "invalid JSON"),
            ("[]", "array root"),
            ("{}", "missing servers"),
            (#"{"servers":[]}"#, "servers is not an object"),
            (#"{"servers":{"bad":{}}}"#, "missing command"),
            (#"{"servers":{"bad":{"command":""}}}"#, "blank command"),
            (#"{"servers":{"bad":{"command":"x","args":"one"}}}"#, "args is not an array"),
            (#"{"servers":{"bad":{"command":"x","args":[1]}}}"#, "args contains a non-string"),
            (#"{"servers":{"bad":{"command":"x","args":null}}}"#, "args is null"),
            (#"{"servers":{"bad":{"command":"x","env":[]}}}"#, "env is not an object"),
            (#"{"servers":{"bad":{"command":"x","env":{"K":1}}}}"#, "env value is not a string"),
            (#"{"servers":{"bad":{"command":"x","env":null}}}"#, "env is null"),
            (#"{"servers":{" bad":{"command":"x"}}}"#, "server name has whitespace"),
            (#"{"servers":{"":{"command":"x"}}}"#, "empty server name"),
        ]
        for (raw, message) in invalidInputs {
            try expectMCPConfigError(Data(raw.utf8), message)
        }

        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-missing-mcp-\(UUID().uuidString).json")
        let empty = try MCPConfiguration.load(from: missingURL)
        try expect(empty.servers.isEmpty, "missing config file means no servers")
        try expect(MCPConfiguration.defaultURL.path.hasSuffix("/Library/Application Support/Mac/mcp.json"),
                   "default config path")
    }

    // MARK: - Skills formatting

    @MainActor
    private static func skillsFormattingChecks() async throws {
        let skills = [
            Skill(name: "Open Notes", summary: "Opens Notes", steps: [
                SkillStep(op: "app_open", label: "Open Notes", arguments: ["name": "Notes"]),
                SkillStep(
                    op: "ui_type",
                    label: "Type note",
                    arguments: ["text": "hello world", "replace": "true"],
                    expect: "a note is visible"
                ),
            ]),
            Skill(name: "Quiet", summary: "", steps: [
                SkillStep(op: "ui_keys", label: "", arguments: ["keys": "escape"]),
            ]),
        ]
        let payload = SkillsTools.payload(skills)
        try expectEqual(payload.skills.count, 2, "skills payload count")
        let expectedText = """
        Skill "Open Notes" — Opens Notes
        1. app_open: Open Notes name=Notes
        2. ui_type: Type note replace=true text="hello world"

        Skill "Quiet"
        1. ui_keys: keys=escape
        """
        try expectEqual(payload.text, expectedText, "compact skills text")

        let first = try require(payload.skills.first, "first skill payload")
        try expectEqual(first["name"] as? String, "Open Notes", "skill name field")
        try expectEqual(first["summary"] as? String, "Opens Notes", "skill summary field")
        let steps = try require(first["steps"] as? [[String: Any]], "first skill steps")
        try expectEqual(steps.count, 2, "step count")
        try expectEqual(steps[0]["op"] as? String, "app_open", "step op field")
        try expectEqual(steps[0]["label"] as? String, "Open Notes", "step label field")
        try expectEqual(steps[0]["arguments"] as? [String: String], ["name": "Notes"], "step args field")
        try expect(steps[0]["expect"] == nil, "missing expect is omitted")
        try expectEqual(steps[1]["expect"] as? String, "a note is visible", "step expect field")

        let many = (0..<25).map { index in
            Skill(
                name: "Skill \(index)",
                summary: "Summary \(index)",
                steps: (0..<45).map { step in
                    SkillStep(op: "ui_keys", label: "Step \(step)", arguments: ["keys": "down"])
                }
            )
        }
        let bounded = SkillsTools.payload(many)
        try expectEqual(bounded.skills.count, 20, "skills capped at 20")
        for item in bounded.skills {
            let stepList = try require(item["steps"] as? [[String: Any]], "capped skill steps")
            try expectEqual(stepList.count, 40, "steps capped at 40")
        }
        try expect(bounded.text.count <= SkillsTools.textLimit, "skills text is capped")
        try expectEqual(SkillsTools.formatText([]), "No saved skills.", "empty skills text")
    }

    // MARK: - Error mapping

    @MainActor
    private static func browserErrorMappingChecks() async throws {
        let unavailable = BrowserErrorMapping.failure(for: .transportUnavailable)
        try expectEqual(unavailable.code, "browser_bridge_unavailable", "transport error code")
        try expectEqual(
            unavailable.message,
            "The browser bridge is not connected. Load the Mac Browser Bridge extension and allow access in Settings.",
            "transport error message"
        )
        let request = BrowserErrorMapping.failure(
            for: .requestFailed(code: "unknown_ref", message: "private page text")
        )
        try expectEqual(request.code, "browser_request_failed", "request failure code")
        try expect(!request.message.contains("private page text"), "request failure hides browser text")
        try expectEqual(
            BrowserErrorMapping.message(forCode: "page_changed"),
            "The page changed. Take a fresh browser snapshot.",
            "page_changed message"
        )
        try expectEqual(
            BrowserErrorMapping.message(forCode: "stale_ref"),
            "These references are from an older snapshot. Take a fresh browser snapshot.",
            "stale_ref message"
        )
        try expectEqual(
            BrowserErrorMapping.message(forCode: "protected_field"),
            "Protected fields cannot be changed.",
            "protected_field message"
        )
        try expectEqual(
            BrowserErrorMapping.message(forCode: "element_hidden"),
            "The element is not visible.",
            "element_hidden message"
        )
        try expectEqual(
            BrowserErrorMapping.message(forCode: "element_disabled"),
            "The element is disabled.",
            "element_disabled message"
        )
        try expectEqual(
            BrowserErrorMapping.message(forCode: "snapshot_required"),
            "Take a browser_snapshot before acting on the page.",
            "snapshot_required message"
        )
        for error in [BrowserBridgeError.encodingFailed, .invalidResponse, .decodingFailed] {
            let mapped = BrowserErrorMapping.failure(for: error)
            try expectEqual(mapped.code, "browser_request_failed", "browser bridge error code")
        }
    }

    @MainActor
    private static func mcpErrorMappingChecks() async throws {
        let timeout = MCPErrorMapping.failure(for: MCPError.timeout)
        try expectEqual(timeout.code, "mcp_failed", "timeout code")
        try expectEqual(timeout.message, "The MCP server timed out.", "timeout message")
        let rpc = MCPErrorMapping.failure(
            for: MCPError.rpcError(-32603, "private server content")
        )
        try expectEqual(rpc.code, "mcp_failed", "rpc error code")
        try expect(!rpc.message.contains("private server content"), "rpc error hides server message")
        for error in [MCPError.notStarted, .processFailed, .badResponse] {
            let mapped = MCPErrorMapping.failure(for: error)
            try expectEqual(mapped.code, "mcp_failed", "mcp error code")
        }
        let unknown = MCPErrorMapping.failure(for: NSError(domain: "test", code: 1))
        try expectEqual(unknown.code, "mcp_failed", "unknown error code")
        try expectEqual(unknown.message, "The MCP call failed.", "unknown error message")
        let cancelled = MCPErrorMapping.failure(for: CancellationError())
        try expectEqual(cancelled.code, "mcp_failed", "cancellation code")
    }

    // MARK: - Browser bridge unavailable

    @MainActor
    private static func browserSnapshotUnavailableChecks() async throws {
        let registry = ToolRegistry()
        let snapshot = await registry.execute(name: "browser_snapshot", arguments: [:])
        try expect(!snapshot.ok, "browser_snapshot fails without a bridge")
        try expectEqual(snapshot.error, "browser_bridge_unavailable", "snapshot bridge error code")
        try expectEqual(
            snapshot.output["message"] as? String,
            BrowserErrorMapping.bridgeUnavailableMessage,
            "snapshot bridge error message"
        )
        let click = await registry.execute(name: "browser_click", arguments: ["ref": 1])
        try expect(!click.ok, "browser_click fails without a bridge")
        try expectEqual(click.error, "browser_bridge_unavailable", "click bridge error code")
        let scroll = await registry.execute(name: "browser_scroll", arguments: [:])
        try expect(!scroll.ok, "browser_scroll fails without a bridge")
        try expectEqual(scroll.error, "browser_bridge_unavailable", "scroll bridge error code")
        let wait = await registry.execute(
            name: "browser_wait",
            arguments: ["expect_text": "Done", "timeout_ms": 500]
        )
        try expect(!wait.ok, "browser_wait fails without a bridge")
        try expectEqual(wait.error, "browser_bridge_unavailable", "wait bridge error code")
        let status = await registry.execute(name: "browser_status", arguments: [:])
        try expect(status.ok, "browser_status always reports structured status")
        try expectEqual(status.output["hostRunning"] as? Bool, false, "host not running without a bridge")
        try expectEqual(status.output["connected"] as? Bool, false, "extension not connected without a bridge")
        try expectEqual(status.output["activePage"] as? Bool, false, "no active page without a bridge")
        try expectEqual(status.output["error"] as? String, "transport_unavailable", "status error code")
    }
}
