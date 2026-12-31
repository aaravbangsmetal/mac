import Foundation
import SwiftUI
import MacKit

/// Pure-logic checks for the native shell. They never create windows or start
/// the engine, so they are deterministic in CI and headless runs.
enum ShellChecks {
    @MainActor
    static func register() {
        coreWireChecks()
        reducerChecks()
        geometryChecks()
        notchChecks()
        overlayChecks()
    }

    // MARK: - Core wire

    @MainActor
    private static func coreWireChecks() {
        check("shell.corewire.roundTrip") {
            let message: [String: Any] = ["type": "state", "state": "listening"]
            guard let data = CoreWire.encode(message) else {
                throw CheckFailure("CoreWire.encode returned nil for a valid object")
            }
            guard let decoded = CoreWire.decode(data) else {
                throw CheckFailure("CoreWire.decode returned nil for encoded data")
            }
            try expectEqual(decoded.type, "state", "message type")
            try expectEqual(decoded.dictionary["state"] as? String, "listening", "message field")

            var padded = data
            padded.append(contentsOf: [0x0A, 0x00, 0x0A, 0x20])
            try expectEqual(CoreWire.decode(padded)?.type, "state", "trailing whitespace and NUL are ignored")

            try expect(CoreWire.decode(Data()) == nil, "empty data is rejected")
            try expect(CoreWire.decode(Data("not json".utf8)) == nil, "malformed JSON is rejected")
            try expect(CoreWire.decode(Data("[1,2,3]".utf8)) == nil, "non-object JSON is rejected")
            try expect(CoreWire.encode(["when": Date()]) == nil, "invalid JSON objects are rejected")

            let fromC = "{\"type\":\"say\"}".withCString { pointer in
                CoreWire.decode(cString: pointer, length: 14)
            }
            try expectEqual(fromC?.type, "say", "C string decode")
            let emptyC = "".withCString { pointer in
                CoreWire.decode(cString: pointer, length: 0)
            }
            try expect(emptyC == nil, "empty C string is rejected")
        }

        check("shell.corewire.encoding") {
            let encoded = CoreWire.encode(["type": "user.final", "text": "hi", "source": "typed"])
            guard let encoded, let text = String(data: encoded, encoding: .utf8) else {
                throw CheckFailure("could not encode user.final")
            }
            try expect(text.contains("\"type\":\"user.final\""), "type is present")
            try expect(text.contains("\"source\":\"typed\""), "source is present")
            try expect(!text.contains("\n"), "single-line JSON")
            try expect(CoreWire.encode(["bad": NSNull(), "ok": 1]) != nil, "NSNull is valid JSON")
        }
    }

    // MARK: - Reducer

    @MainActor
    private static func reducerChecks() {
        check("shell.reducer.phaseMapping") {
            try expectEqual(NotchPhaseMapper.phase(for: "idle"), .idle, "idle")
            try expectEqual(NotchPhaseMapper.phase(for: "listening"), .listening, "listening")
            try expectEqual(NotchPhaseMapper.phase(for: "thinking"), .thinking, "thinking")
            try expectEqual(NotchPhaseMapper.phase(for: "acting"), .acting, "acting")
            try expectEqual(NotchPhaseMapper.phase(for: "speaking"), .speaking, "speaking")
            try expectEqual(NotchPhaseMapper.phase(for: "failed"), .failed, "failed")
            try expect(NotchPhaseMapper.phase(for: "napping") == nil, "unknown phase maps to nil")
        }

        check("shell.reducer.state") {
            var reducer = SessionReducer()
            let listening = reducer.apply(type: "state", fields: ["state": "listening"])
            try expect(listening.isEmpty, "listening has no side effects")
            try expectEqual(reducer.state.phase, .listening, "phase listening")
            try expect(reducer.state.sessionOpen, "session open after listening")

            _ = reducer.apply(type: "step", fields: ["label": "Read the screen", "status": "running"])
            _ = reducer.apply(type: "confirm", fields: ["id": "c1", "name": "ui_press", "reason": "Send it", "arguments": [String: Any]()])
            let idle = reducer.apply(type: "state", fields: ["state": "idle"])
            try expectEqual(idle, [.clearEphemeral], "idle clears overlay ephemera")
            try expectEqual(reducer.state.phase, .idle, "phase idle")
            try expect(!reducer.state.sessionOpen, "session closed on idle")
            try expect(reducer.state.stepLabel == nil, "idle clears step label")
            try expect(reducer.state.stepStatus == nil, "idle clears step status")
            try expect(reducer.state.confirmation == nil, "idle clears confirmation")
            try expect(reducer.state.notice == nil, "idle clears notice")

            let thinking = reducer.apply(type: "state", fields: ["state": "thinking"])
            try expect(thinking.isEmpty, "thinking has no side effects")
            try expectEqual(reducer.state.phase, .thinking, "phase thinking")
            try expect(reducer.state.sessionOpen, "thinking keeps session open")

            _ = reducer.apply(type: "state", fields: ["state": "acting"])
            try expectEqual(reducer.state.phase, .acting, "phase acting")
            _ = reducer.apply(type: "state", fields: ["state": "speaking"])
            try expectEqual(reducer.state.phase, .speaking, "phase speaking")
            _ = reducer.apply(type: "state", fields: ["state": "failed"])
            try expectEqual(reducer.state.phase, .failed, "phase failed")

            let unknown = reducer.apply(type: "state", fields: ["state": "napping"])
            try expect(unknown.isEmpty, "unknown state ignored")
            try expectEqual(reducer.state.phase, .failed, "unknown state leaves phase alone")
            try expect(reducer.apply(type: "totally.unknown", fields: [:]).isEmpty, "unknown message ignored")

            let raw = reducer.apply(RawMessage(["type": "state", "state": "idle"]))
            try expectEqual(raw, [.clearEphemeral], "RawMessage overload produces the same effect")
            try expectEqual(reducer.state.phase, .idle, "RawMessage overload leaves phase idle")
        }

        check("shell.reducer.step") {
            var reducer = SessionReducer()
            _ = reducer.apply(type: "step", fields: ["id": "call_1", "label": "Read the screen", "status": "running"])
            try expectEqual(reducer.state.stepLabel, "Read the screen", "step label")
            try expectEqual(reducer.state.stepStatus, .running, "step running")

            _ = reducer.apply(type: "step", fields: ["status": "done"])
            try expectEqual(reducer.state.stepLabel, "Read the screen", "label survives an update without one")
            try expectEqual(reducer.state.stepStatus, .done, "step done")

            _ = reducer.apply(type: "step", fields: ["label": "Click the button", "status": "failed"])
            try expectEqual(reducer.state.stepLabel, "Click the button", "new step label")
            try expectEqual(reducer.state.stepStatus, .failed, "step failed")

            _ = reducer.apply(type: "step", fields: ["label": "Odd status", "status": "sideways"])
            try expectEqual(reducer.state.stepStatus, .running, "unknown status defaults to running")
            try expectEqual(StepStatus(raw: nil), .running, "missing status defaults to running")
            try expectEqual(StepStatus(raw: "DONE"), .done, "status parsing is case-insensitive")
        }

        check("shell.reducer.say") {
            var reducer = SessionReducer()
            _ = reducer.apply(type: "state", fields: ["state": "thinking"])
            try expect(reducer.apply(type: "say.delta", fields: ["text": ""]).isEmpty, "empty delta ignored")
            let first = reducer.apply(type: "say.delta", fields: ["text": "Done. "])
            try expectEqual(first, [.streamAnswer("Done. ")], "first delta streams")
            try expectEqual(reducer.state.streamingAnswer, "Done. ", "streaming text grows")
            let second = reducer.apply(type: "say.delta", fields: ["text": "Opened Notes."])
            try expectEqual(second, [.streamAnswer("Done. Opened Notes.")], "delta appends")
            try expectEqual(reducer.state.streamingAnswer, "Done. Opened Notes.", "full streaming text")

            let final = reducer.apply(type: "say", fields: ["text": "Done. Opened Notes.", "done": true])
            try expectEqual(final, [.showAnswer("Done. Opened Notes.")], "say shows final answer")
            try expectEqual(reducer.state.answer, "Done. Opened Notes.", "answer stored")
            try expectEqual(reducer.state.streamingAnswer, "", "streaming cleared after final")
            try expectEqual(reducer.state.line, nil, "line cleared by final answer")
        }

        check("shell.reducer.toolCall") {
            var reducer = SessionReducer()
            let effects = reducer.apply(type: "tool.call", fields: [
                "id": "call_1",
                "name": "cursor_point",
                "arguments": ["x": 10, "y": 20],
            ])
            try expectEqual(effects.count, 1, "one tool call effect")
            guard case .toolCall(let request)? = effects.first else {
                throw CheckFailure("expected a toolCall effect")
            }
            try expectEqual(request.id, "call_1", "call id")
            try expectEqual(request.name, "cursor_point", "call name")
            try expectEqual(request.arguments["x"] as? Int, 10, "argument x")
            try expectEqual(request.arguments["y"] as? Int, 20, "argument y")

            let nameless = reducer.apply(type: "tool.call", fields: ["id": "call_2"])
            guard case .toolCall(let namelessRequest)? = nameless.first else {
                throw CheckFailure("a call with an id must still be answered")
            }
            try expectEqual(namelessRequest.id, "call_2", "id preserved without a name")
            try expectEqual(namelessRequest.name, "", "missing name becomes empty")
            try expect(namelessRequest.arguments.isEmpty, "missing arguments become empty")

            let noArguments = reducer.apply(type: "tool.call", fields: ["id": "call_3", "name": "clipboard_get"])
            guard case .toolCall(let emptyRequest)? = noArguments.first else {
                throw CheckFailure("expected toolCall without arguments")
            }
            try expect(emptyRequest.arguments.isEmpty, "arguments default to empty")

            let badArguments = reducer.apply(type: "tool.call", fields: ["id": "call_4", "name": "wait", "arguments": "nope"])
            guard case .toolCall(let fallbackRequest)? = badArguments.first else {
                throw CheckFailure("malformed arguments should still yield a call")
            }
            try expect(fallbackRequest.arguments.isEmpty, "non-object arguments become empty")
            try expect(reducer.apply(type: "tool.call", fields: ["name": "screen_read"]).isEmpty, "call without id is ignored")
        }

        check("shell.reducer.confirm") {
            var reducer = SessionReducer()
            let effects = reducer.apply(type: "confirm", fields: [
                "id": "call_2",
                "name": "ui_press",
                "reason": "Sending a message",
                "arguments": ["b": 2, "a": 1],
            ])
            try expect(effects.isEmpty, "confirm has no side effects")
            guard let confirmation = reducer.state.confirmation else {
                throw CheckFailure("expected a confirmation")
            }
            try expectEqual(confirmation.id, "call_2", "confirmation id")
            try expectEqual(confirmation.name, "ui_press", "confirmation name")
            try expectEqual(confirmation.reason, "Sending a message", "confirmation reason")
            try expectEqual(confirmation.argumentsText, "{\"a\":1,\"b\":2}", "arguments rendered deterministically")
            try expectEqual(ConfirmationPrompt.question(for: confirmation), "Sending a message?", "question gets a question mark")

            reducer.clearConfirmation(id: "other")
            try expect(reducer.state.confirmation != nil, "unrelated id does not clear the prompt")
            reducer.clearConfirmation(id: "call_2")
            try expect(reducer.state.confirmation == nil, "matching id clears the prompt")

            let noReason = ConfirmationRequest(id: "x", name: "ui_type", reason: "", argumentsText: "{}")
            try expectEqual(ConfirmationPrompt.question(for: noReason), "Allow ui_type?", "fallback question")
            let asked = ConfirmationRequest(id: "y", name: "shell_run", reason: "Run this command?", argumentsText: "{}")
            try expectEqual(ConfirmationPrompt.question(for: asked), "Run this command?", "existing question mark kept")
            try expectEqual(ConfirmationPrompt.question(for: ConfirmationRequest(id: "z", name: "", reason: "", argumentsText: "{}")), "Allow this action?", "empty fallback")
            try expectEqual(ConfirmationPrompt.argumentsText([String: Any]()), "{}", "empty arguments text")

            let malformed = reducer.apply(type: "confirm", fields: ["name": "ui_press"])
            try expect(malformed.isEmpty, "confirm without id ignored")
        }

        check("shell.reducer.notice") {
            var reducer = SessionReducer()
            _ = reducer.apply(type: "state", fields: ["state": "listening"])
            let effects = reducer.apply(type: "notice", fields: [
                "code": "missing_key",
                "message": "Add an API key in Settings › Brains.",
                "open": "brains",
            ])
            try expect(effects.isEmpty, "notice has no side effects")
            try expectEqual(reducer.state.notice?.code, "missing_key", "notice code")
            try expectEqual(reducer.state.notice?.message, "Add an API key in Settings › Brains.", "notice message")
            try expectEqual(reducer.state.notice?.open, "brains", "notice open target")

            try expectEqual(NoticeOpenTarget(open: "brains"), .brains, "brains mapping")
            try expectEqual(NoticeOpenTarget(open: "permissions"), .permissions, "permissions mapping")
            try expectEqual(NoticeOpenTarget(open: "settings"), .settings, "settings mapping")
            try expectEqual(NoticeOpenTarget(open: "general"), .settings, "general maps to settings")
            try expectEqual(NoticeOpenTarget(open: " Brains "), .brains, "mapping trims and lowercases")
            try expect(NoticeOpenTarget(open: "somewhere") == nil, "unknown target has no tab")
            try expect(NoticeOpenTarget(open: nil) == nil, "missing target has no tab")
            try expect(NoticeOpenTarget(open: "  ") == nil, "blank target has no tab")

            _ = reducer.apply(type: "state", fields: ["state": "listening"])
            try expect(reducer.state.notice != nil, "notice stays visible while listening")
            let idle = reducer.apply(type: "state", fields: ["state": "idle"])
            try expect(idle.contains(.clearEphemeral), "idle clears overlay")
            try expect(reducer.state.notice == nil, "idle clears the notice")

            _ = reducer.apply(type: "notice", fields: ["code": "timeout", "message": "Timed out."])
            try expectEqual(reducer.state.notice?.code, "timeout", "second notice replaces the first")
            try expect(reducer.state.notice?.open == nil, "notice without open target")
            reducer.clearNotice()
            try expect(reducer.state.notice == nil, "clearNotice removes it")
        }

        check("shell.reducer.turnDone") {
            var reducer = SessionReducer()
            _ = reducer.apply(type: "state", fields: ["state": "listening"])
            _ = reducer.apply(type: "state", fields: ["state": "thinking"])
            _ = reducer.apply(type: "step", fields: ["label": "Read the screen", "status": "running"])
            _ = reducer.apply(type: "say.delta", fields: ["text": "Done."])
            _ = reducer.apply(type: "say", fields: ["text": "Done.", "done": true])
            _ = reducer.apply(type: "confirm", fields: ["id": "c", "name": "ui_press", "reason": "Send", "arguments": [String: Any]()])
            reducer.setLevel(0.7)
            reducer.notePartial("something")

            let effects = reducer.apply(type: "turn.done", fields: ["status": "ok"])
            try expectEqual(effects, [.turnDone("ok")], "turn done effect")
            try expectEqual(reducer.state.phase, .listening, "listening after ok turn while session is open")
            try expectEqual(reducer.state.lastTurnStatus, "ok", "turn status stored")
            try expect(reducer.state.stepLabel == nil && reducer.state.stepStatus == nil, "step cleared")
            try expect(reducer.state.confirmation == nil, "confirmation cleared")
            try expectEqual(reducer.state.streamingAnswer, "", "streaming cleared")
            try expectEqual(reducer.state.partialText, "", "partial cleared")
            try expectEqual(reducer.state.level, 0, "level reset")
            try expectEqual(reducer.state.line, "Done", "done line shown when there was an answer")

            var closed = SessionReducer()
            closed.markSessionStopped()
            let cancelled = closed.apply(type: "turn.done", fields: ["status": "cancelled"])
            try expectEqual(cancelled, [.turnDone("cancelled")], "cancelled effect")
            try expectEqual(closed.state.phase, .idle, "idle after a turn while session is closed")
            try expect(closed.state.line == nil, "no line for cancelled turns")

            var failed = SessionReducer()
            failed.markSessionStarted()
            _ = failed.apply(type: "state", fields: ["state": "thinking"])
            _ = failed.apply(type: "notice", fields: ["code": "provider_error", "message": "Provider error."])
            _ = failed.apply(type: "turn.done", fields: ["status": "failed"])
            try expectEqual(failed.state.phase, .listening, "listening after a failed turn")
            try expect(failed.state.line == nil, "notice carries the failure")
            try expect(failed.state.notice != nil, "notice retained through failed turn.done")

            var failedQuiet = SessionReducer()
            failedQuiet.markSessionStarted()
            _ = failedQuiet.apply(type: "turn.done", fields: ["status": "failed"])
            try expectEqual(failedQuiet.state.line, "Failed", "fallback failed line without a notice")
        }

        check("shell.reducer.localActions") {
            var reducer = SessionReducer()
            reducer.markSessionStarted()
            try expect(reducer.state.sessionOpen, "markSessionStarted opens the session")
            try expectEqual(reducer.state.phase, .listening, "markSessionStarted listens")

            reducer.notePartial("open the")
            try expectEqual(reducer.state.partialText, "open the", "partial stored")

            reducer.setLevel(2.5)
            try expectEqual(reducer.state.level, 1, "level clamps high")
            reducer.setLevel(-0.4)
            try expectEqual(reducer.state.level, 0, "level clamps low")
            reducer.setLevel(.nan)
            try expectEqual(reducer.state.level, 0, "non-finite level becomes zero")
            reducer.setLevel(.infinity)
            try expectEqual(reducer.state.level, 0, "infinite level becomes zero")

            reducer.markSessionStarted()
            _ = reducer.apply(type: "notice", fields: ["code": "timeout", "message": "Timed out."])
            reducer.notePartial("hello")
            reducer.beginTurn()
            try expectEqual(reducer.state.phase, .thinking, "beginTurn moves to thinking")
            try expect(reducer.state.line == nil, "beginTurn clears line")
            try expect(reducer.state.notice == nil, "beginTurn clears notice")
            try expect(reducer.state.partialText.isEmpty, "beginTurn clears partial")
            try expect(reducer.state.answer == nil, "beginTurn clears last answer")

            reducer.beginInterrupt()
            try expectEqual(reducer.state.phase, .listening, "interrupt returns to listening while open")
            try expectEqual(reducer.state.level, 0, "interrupt resets level")

            reducer.markSessionStopped()
            try expect(!reducer.state.sessionOpen, "markSessionStopped closes the session")
            try expectEqual(reducer.state.phase, .idle, "markSessionStopped goes idle")
            reducer.beginInterrupt()
            try expectEqual(reducer.state.phase, .idle, "interrupt returns to idle while closed")

            reducer.setMuted(true)
            try expect(reducer.state.muted, "mute flag stored")
        }
    }

    // MARK: - Geometry

    @MainActor
    private static func geometryChecks() {
        check("shell.geometry.coordinates") {
            let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
            let desktop = OverlayGeometry.desktopFrame([primary, right])
            try expectEqual(desktop, CGRect(x: 0, y: 0, width: 3360, height: 1080), "desktop union")
            try expectEqual(OverlayGeometry.desktopFrame([]), .zero, "empty desktop frame")
            try expectEqual(OverlayGeometry.desktopFrame([primary]), primary, "single screen frame")

            let topLeft = CGPoint(x: 100, y: 50)
            let appKit = OverlayGeometry.appKitPoint(fromTopLeft: topLeft, desktopFrame: desktop)
            try expectEqual(appKit, CGPoint(x: 100, y: 1030), "top-left to AppKit")
            let roundTrip = OverlayGeometry.topLeftPoint(fromAppKit: appKit, desktopFrame: desktop)
            try expectEqual(roundTrip, topLeft, "round trip")
            try expectEqual(
                OverlayGeometry.topLeftPoint(fromAppKit: .zero, desktopFrame: desktop),
                CGPoint(x: 0, y: 1080),
                "bottom-left AppKit origin maps to bottom-left top-left point"
            )

            let rect = CGRect(x: 10, y: 20, width: 80, height: 24)
            let appKitRect = OverlayGeometry.appKitRect(fromTopLeft: rect, desktopFrame: desktop)
            try expectEqual(appKitRect, CGRect(x: 10, y: 1036, width: 80, height: 24), "rect conversion")
            try expectEqual(appKitRect.maxY, desktop.maxY - rect.minY, "rect top edge")

            let panelOrigin = OverlayGeometry.panelOriginTopCenter(
                screenFrame: primary,
                size: CGSize(width: 420, height: 100)
            )
            try expectEqual(panelOrigin, CGPoint(x: 510, y: 800), "notch origin is top center of the full frame")
            try expectEqual(panelOrigin.x + 420 / 2, primary.midX, "notch is horizontally centered")
            try expectEqual(panelOrigin.y + 100, primary.maxY, "notch touches the physical top edge")

            let cursorSize = CGSize(width: 64, height: 64)
            let hotspot = CGPoint(x: 22, y: 22)
            let cursorOrigin = OverlayGeometry.cursorPanelOrigin(
                topLeft: CGPoint(x: 200, y: 100),
                desktopFrame: desktop,
                panelSize: cursorSize,
                hotspot: hotspot
            )
            try expectEqual(cursorOrigin, CGPoint(x: 178, y: 938), "cursor panel origin")
            try expectEqual(cursorOrigin.x + hotspot.x, 200, "cursor hotspot x lands on the point")
            try expectEqual(
                cursorOrigin.y + (cursorSize.height - hotspot.y),
                OverlayGeometry.appKitPoint(fromTopLeft: CGPoint(x: 200, y: 100), desktopFrame: desktop).y,
                "cursor hotspot y lands on the point"
            )

            let cardOrigin = OverlayGeometry.answerCardOrigin(
                screenFrame: primary,
                visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
                size: CGSize(width: 320, height: 120)
            )
            try expectEqual(cardOrigin, CGPoint(x: 1104, y: 747), "answer card origin under the menu bar")

            let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            let multi = OverlayGeometry.desktopFrame([primary, left])
            try expectEqual(multi, CGRect(x: -1920, y: 0, width: 3360, height: 1080), "union with a left display")
            try expectEqual(
                OverlayGeometry.appKitPoint(fromTopLeft: .zero, desktopFrame: multi),
                CGPoint(x: 0, y: 1080),
                "absolute global x is unchanged on a left display"
            )
        }
    }

    // MARK: - Notch

    @MainActor
    private static func notchChecks() {
        check("shell.notch.layout") {
            let idle = NotchState()
            try expect(!NotchLayout.isExpanded(for: idle), "idle is compact")
            try expect(!NotchLayout.isExpanded(for: NotchState(phase: .listening)), "listening without partial is compact")
            try expect(NotchLayout.isExpanded(for: NotchState(phase: .listening, partialText: "open the")), "partial expands the notch")
            try expect(NotchLayout.isExpanded(for: NotchState(phase: .thinking)), "thinking expands")
            try expect(NotchLayout.isExpanded(for: NotchState(phase: .acting, stepLabel: "Click the button")), "acting expands")
            try expect(NotchLayout.isExpanded(for: NotchState(phase: .speaking)), "speaking expands")
            try expect(NotchLayout.isExpanded(for: NotchState(phase: .failed)), "failed expands")
            try expect(
                NotchLayout.isExpanded(for: NotchState(notice: NoticeState(code: "missing_key", message: "Add a key", open: "brains"))),
                "notice expands"
            )
            try expect(
                NotchLayout.isExpanded(for: NotchState(confirmation: ConfirmationRequest(id: "1", name: "ui_press", reason: "Send", argumentsText: "{}"))),
                "confirmation expands"
            )
            try expect(NotchLayout.isExpanded(for: NotchState(line: "Done")), "done line expands briefly")

            let hardwareCompact = NotchLayout.size(for: idle, hasHardwareNotch: true)
            let pillCompact = NotchLayout.size(for: idle, hasHardwareNotch: false)
            try expectEqual(hardwareCompact, CGSize(width: 220, height: 34), "hardware compact shape")
            try expectEqual(pillCompact, CGSize(width: 168, height: 28), "external pill shape")

            let actingState = NotchState(phase: .acting, stepLabel: "Click the button")
            let expanded = NotchLayout.size(
                for: actingState,
                hasHardwareNotch: true
            )
            try expect(expanded.width > hardwareCompact.width, "expanded is wider than compact")
            try expect(expanded.width <= NotchLayout.expandedWidth, "expanded width capped")
            try expect(expanded.height > hardwareCompact.height, "expanded is taller than compact")
            try expect(expanded.height <= NotchLayout.maxShapeHeight, "expanded height capped")

            let pillExpanded = NotchLayout.size(
                for: NotchState(phase: .thinking, stepLabel: "Read the screen"),
                hasHardwareNotch: false
            )
            try expect(pillExpanded.width < expanded.width, "external expanded shape is narrower than hardware")
            try expect(pillExpanded.width <= NotchLayout.pillExpandedWidth, "external width capped")

            let busy = NotchState(
                phase: .thinking,
                partialText: String(repeating: "word ", count: 30),
                stepLabel: "Read the screen",
                notice: NoticeState(code: "timeout", message: "Timed out waiting for the provider.", open: "settings"),
                line: "Done"
            )
            let busySize = NotchLayout.size(for: busy, hasHardwareNotch: true)
            try expect(busySize.height <= NotchLayout.maxShapeHeight, "busy height capped")
            try expect(busySize.width <= NotchLayout.expandedWidth, "busy width capped")
            try expect(busySize.height > expanded.height, "notice adds height")

            let hardwarePanel = NotchLayout.panelSize(for: actingState, hasHardwareNotch: true)
            try expectEqual(hardwarePanel, expanded, "hardware panel matches the shape exactly")
            let pillPanel = NotchLayout.panelSize(for: idle, hasHardwareNotch: false)
            try expectEqual(pillPanel, CGSize(width: 168, height: 34), "pill panel adds the top gap")
            try expect(NotchLayout.pillExpandedWidth <= NotchLayout.expandedWidth, "pill stays compact")
        }

        check("shell.notch.shape") {
            try await MainActor.run {
                let shape = NotchShape(topCornerRadius: 10, bottomCornerRadius: 16)
                let rect = CGRect(x: 0, y: 0, width: 300, height: 48)
                let path = shape.path(in: rect)
                try expect(!path.isEmpty, "notch path is not empty")
                try expect(abs(path.boundingRect.width - 300) < 0.01, "path spans the full width")
                try expect(abs(path.boundingRect.height - 48) < 0.01, "path spans the full height")
                try expect(path.contains(CGPoint(x: 150, y: 24)), "center is inside the notch")
                try expect(path.contains(CGPoint(x: 150, y: 2)), "top edge is inside the notch")
                try expect(path.contains(CGPoint(x: 1, y: 0.5)), "top edge stays wide next to the corner")
                try expect(!path.contains(CGPoint(x: 0.5, y: 5)), "concave top ear narrows the shape away from the top edge")
                try expect(!path.contains(CGPoint(x: 299.5, y: 5)), "both top ears are concave")
                try expect(path.contains(CGPoint(x: 2, y: 5)), "shape stays solid inside the ear")
                try expect(shape.path(in: .zero).isEmpty, "zero rect produces an empty path")

                let clamped = NotchShape(topCornerRadius: 500, bottomCornerRadius: 500)
                let clampedPath = clamped.path(in: rect)
                try expect(!clampedPath.isEmpty, "large radii clamp instead of breaking")
                try expect(clampedPath.boundingRect.width <= 300.01, "clamped path stays in bounds")

                var animated = shape
                animated.animatableData = AnimatablePair(4, 8)
                try expectEqual(animated.topCornerRadius, 4, "animatable top radius")
                try expectEqual(animated.bottomCornerRadius, 8, "animatable bottom radius")
                try expectEqual(animated.animatableData.first, 4, "animatable data round trip")
            }
        }
    }

    // MARK: - Overlay

    @MainActor
    private static func overlayChecks() {
        check("shell.overlay.answerCard") {
            try expectEqual(AnswerCardLayout.dismissDelay(for: "Done."), 6, "short answers linger for six seconds")
            try expect(abs(AnswerCardLayout.dismissDelay(for: String(repeating: "a", count: 360)) - 20) < 0.001, "long answers get reading time")
            try expect(abs(AnswerCardLayout.dismissDelay(for: String(repeating: "a", count: 180)) - 10) < 0.001, "reading speed is 18 characters per second")
            try expectEqual(AnswerCardLayout.dismissDelay(for: ""), 6, "empty text still waits six seconds")

            let short = AnswerCardLayout.size(for: "Done.")
            let long = AnswerCardLayout.size(for: String(repeating: "Sentence with some words. ", count: 40))
            try expect(short.width >= AnswerCardLayout.minWidth, "short answer respects minimum width")
            try expect(short.width <= AnswerCardLayout.maxWidth, "short answer respects maximum width")
            try expect(long.width <= AnswerCardLayout.maxWidth, "long answer width capped")
            try expect(long.width >= short.width, "long answer is not narrower")
            try expect(long.height <= AnswerCardLayout.maxCardHeight, "long answer height capped")
            try expect(long.height >= short.height, "long answer is taller")
            try expect(AnswerCardLayout.size(for: "").width >= AnswerCardLayout.minWidth, "empty text has a usable size")

            let markdown = AnswerMarkdown.render("**Done.** See [docs](https://example.com)")
            let rendered = String(markdown.characters)
            try expect(!rendered.contains("https://example.com"), "links are stripped from the card")
            try expect(rendered.contains("Done."), "bold text is kept")
            try expect(rendered.contains("See docs"), "link title is kept as plain text")
            try expect(markdown.runs.allSatisfy { markdown[$0.range].link == nil }, "no live links remain")
        }

        check("shell.overlay.marks") {
            let circle = MarkSpec.parse([
                "shape": "circle",
                "x": 100,
                "y": 60,
                "w": 80,
                "h": 40,
                "label": "Send",
            ])
            try expectEqual(circle?.shape, .circle, "circle shape")
            try expectEqual(circle?.rect, CGRect(x: 100, y: 60, width: 80, height: 40), "explicit rect is kept")
            try expectEqual(circle?.label, "Send", "label is kept")

            let box = MarkSpec.parse(["shape": "box", "rect": ["x": 10, "y": 20, "w": 100, "h": 50]])
            try expectEqual(box?.rect, CGRect(x: 10, y: 20, width: 100, height: 50), "rect dictionary")
            let targetRect = MarkSpec.parse(["shape": "box", "target": ["x": 5, "y": 6, "width": 40, "height": 30]])
            try expectEqual(targetRect?.rect, CGRect(x: 5, y: 6, width: 40, height: 30), "target dictionary with width/height")

            let pointCircle = MarkSpec.parse(["shape": "circle", "x": 300, "y": 200])
            try expectEqual(pointCircle?.rect, CGRect(x: 276, y: 176, width: 48, height: 48), "point defaults to a 48pt circle")
            let highlight = MarkSpec.parse(["shape": "highlight", "x": 50, "y": 70])
            try expectEqual(highlight?.rect, CGRect(x: -20, y: 56, width: 140, height: 28), "highlight around a point")
            let underline = MarkSpec.parse(["shape": "underline", "x": 50, "y": 70, "w": 120, "h": 10])
            try expectEqual(underline?.rect, CGRect(x: 50, y: 70, width: 120, height: 10), "underline rect")
            let arrow = MarkSpec.parse(["shape": "arrow", "x": 20, "y": 30, "w": 40, "h": 40])
            try expectEqual(arrow?.shape, .arrow, "arrow shape")
            let emptyLabel = MarkSpec.parse(["shape": "box", "x": 1, "y": 2, "w": 30, "h": 30, "label": ""])
            try expect(emptyLabel?.label == nil, "empty label becomes nil")

            try expect(MarkSpec.parse(["shape": "spiral", "x": 1, "y": 2]) == nil, "unknown shape rejected")
            try expect(MarkSpec.parse(["x": 1, "y": 2]) == nil, "missing shape rejected")
            try expect(MarkSpec.parse(["shape": "circle", "x": "nope", "y": 2]) == nil, "string coordinates rejected")
            try expect(MarkSpec.parse(["shape": "circle", "x": true, "y": 2]) == nil, "boolean coordinates rejected")
            try expect(MarkSpec.parse(["shape": "circle", "label": "nowhere"]) == nil, "shape without geometry rejected")
            try expect(MarkSpec.parse(["shape": "box", "x": 1, "y": 2, "w": 0, "h": 20]) != nil, "zero-size rect falls back to a point")

            let shapes = MarkShape.allCases
            try expectEqual(shapes.count, 5, "five mark shapes")
            for shape in shapes {
                let mark = OverlayMark(shape: shape, rect: CGRect(x: 100, y: 100, width: 60, height: 30), label: "here")
                let path = MarkGeometry.path(for: mark)
                try expect(!path.isEmpty, "path non-empty for \(shape.rawValue)")
                try expect(path.boundingRect.width > 0 && path.boundingRect.height > 0, "bounds for \(shape.rawValue)")
            }

            let edgeArrow = OverlayMark(shape: .arrow, rect: CGRect(x: 2, y: 100, width: 40, height: 20))
            try expect(edgeArrow.arrowStart.x > edgeArrow.rect.maxX, "arrow starts to the right near the left edge")
            let centeredArrow = OverlayMark(shape: .arrow, rect: CGRect(x: 300, y: 100, width: 40, height: 20))
            try expect(centeredArrow.arrowStart.x < centeredArrow.rect.minX, "arrow starts to the left normally")
            try expectEqual(centeredArrow.arrowEnd, CGPoint(x: 320, y: 110), "arrow ends at the rect center")

            let underlineRect = MarkGeometry.underlinePath(in: CGRect(x: 10, y: 10, width: 100, height: 12)).boundingRect
            try expect(underlineRect.width > 0, "underline path has width")
        }

        check("shell.overlay.cursorTiming") {
            try expectEqual(OverlayController.glideDuration(distance: 0), 0.08, "minimum glide is 80 ms")
            try expectEqual(OverlayController.glideDuration(distance: 100), 0.08 + 100.0 / 2400.0, "short glide")
            try expectEqual(OverlayController.glideDuration(distance: 10000), 0.16, "maximum glide is 160 ms")
            try expect(OverlayController.glideDuration(distance: -5) >= 0.08, "negative distance clamps")
            try expect(OverlayController.glideDuration(distance: 400) <= 0.16, "mid glide within range")
            try expect(OverlayController.glideDuration(distance: 400) >= 0.08, "mid glide within range")
        }
    }
}
