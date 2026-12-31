import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Executes every tool in the catalog. Decisions belong to the engine; this
/// type only performs the requested local action and returns a protocol-shaped
/// result. It shares one `PerceptionHub` with the coordinator, checks the
/// observation gate before screen-scoped work, revalidates approvals against
/// the live target revision and never logs content.
@MainActor
public final class ToolRegistry: ToolExecuting {
    public let store: ElementStore
    public let hub: PerceptionHub
    private let reader: ScreenReader
    private let ui: UITools
    private let fileScopes: FileScopeStore
    private var lastObservedGeneration: UInt64 = 0

    public init(hub: PerceptionHub? = nil, fileScopes: FileScopeStore = FileScopeStore()) {
        let resolvedHub = hub ?? PerceptionHub()
        self.hub = resolvedHub
        self.fileScopes = fileScopes
        let store = ElementStore()
        self.store = store
        self.reader = ScreenReader(store: store, exclusions: resolvedHub.exclusions)
        self.ui = UITools(store: store)
        self.lastObservedGeneration = resolvedHub.observation.generation
    }

    /// Protocol entry point without execution context.
    public func execute(name: String, arguments: [String: Any]) async -> ToolResult {
        await execute(name: name, arguments: arguments, context: nil)
    }

    /// Executes one tool call with optional approval context from the
    /// coordinator. Approvals are validated against the current observation
    /// immediately before dispatch; a changed target returns `target_changed`
    /// without performing any effect.
    public func execute(
        name: String,
        arguments: [String: Any],
        context: ToolExecutionContext?
    ) async -> ToolResult {
        if Task.isCancelled {
            return ToolResults.failure(ToolErrorCode.cancelled, "The action was cancelled.")
        }
        let args = ToolArguments(arguments)
        let observation = synchronizeObservation()
        if let failure = ObservationGate.check(
            tool: name,
            observation: observation,
            exclusions: hub.exclusions
        ) {
            return ToolResults.failure(failure.code, failure.message)
        }
        if let token = context?.targetToken,
           (name.hasPrefix("ui_") || name == "overlay_annotate" || name == "draw_mark"),
           (arguments["target"] as? String)?.hasPrefix("#") == true,
           !store.validateTargetToken(token, pid: observation.frontmostPID, generation: observation.generation) {
            return ToolResults.failure(ToolErrorCode.targetChanged, "The observation expired. Read the screen again.")
        }
        if let approval = context?.approval {
            if let failure = ActionPolicy.failure(
                approval,
                name: name,
                arguments: arguments,
                current: currentRevision(from: observation)
            ) {
                return ToolResults.failure(
                    failure.code,
                    failure.message,
                    extra: ["status": "target_changed"]
                )
            }
        }

        switch name {
        case "screen_read":
            return await screenRead(args, observation: observation)
        case "screen_shot":
            return await screenShot(args)
        case "screen_recall":
            return await ExtraTools.screenRecall(args)
        case "screen_zoom":
            return await ExtraTools.screenZoom(args, exclusions: hub.exclusions)
        case "context_digest":
            return await ExtraTools.contextDigest(hub: hub)
        case "browser_snapshot":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserSnapshot()
            }
        case "browser_click":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserClick(args)
            }
        case "browser_focus":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserFocus(args)
            }
        case "browser_type":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserType(args)
            }
        case "browser_select":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserSelect(args)
            }
        case "browser_scroll":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserScroll(args)
            }
        case "browser_wait":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserWait(args)
            }
        case "browser_status":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserStatus()
            }
        case "browser_tabs":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                ExtraTools.browserTabs()
            }
        case "browser_tab_select":
            return await browserCall(name: name, arguments: arguments, observation: observation, context: context) {
                await ExtraTools.browserTabSelect(args)
            }
        case "skills_list":
            return ExtraTools.skillsList()
        case "skills_get":
            do {
                return try ExtraTools.skillsGet(args)
            } catch let failure as ToolFailure {
                return ToolResults.failure(failure.code, failure.message)
            } catch {
                return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for skills_get.")
            }
        case "notes_get":
            do {
                return try ExtraTools.notesGet(args)
            } catch let failure as ToolFailure {
                return ToolResults.failure(failure.code, failure.message)
            } catch {
                return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for notes_get.")
            }
        case "checkpoints_list":
            return ExtraTools.checkpointsList()
        case "checkpoints_get":
            do {
                return try ExtraTools.checkpointsGet(args)
            } catch let failure as ToolFailure {
                return ToolResults.failure(failure.code, failure.message)
            } catch {
                return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for checkpoints_get.")
            }
        case "mcp_servers":
            return await ExtraTools.mcpServers(args)
        case "mcp_list_tools":
            return await ExtraTools.mcpListTools(args)
        case "mcp_call":
            let result = await ExtraTools.mcpCall(args)
            if Task.isCancelled {
                return ToolResults.failure(ToolErrorCode.cancelled, "The MCP call was cancelled.")
            }
            return result
        case "app_open":
            return await AppTools.open(args)
        case "open_url":
            return await AppTools.openURL(args)
        case "app_list":
            return AppControlTools.listApps()
        case "app_close":
            return await AppControlTools.closeApp(args)
        case "window_list":
            return WindowTools.list()
        case "window_focus":
            return await WindowTools.focus(args)
        case "window_arrange":
            return await WindowTools.arrange(args)
        case "window_close":
            return await AppControlTools.closeWindow(args)
        case "window_restore":
            return await AppControlTools.restoreWindow(args)
        case "ui_click":
            return ui.click(args)
        case "ui_press":
            return ui.press(args)
        case "ui_type":
            return await ui.type(args)
        case "ui_keys":
            return ui.keys(args)
        case "ui_focus":
            return ui.focus(args)
        case "ui_set_value":
            return await ui.setValue(args)
        case "ui_scroll":
            return await ui.scroll(args)
        case "ui_move":
            return ui.move(args)
        case "ui_toggle":
            return await ControlTools.toggle(args, store: store)
        case "ui_select":
            return await ControlTools.select(args, store: store)
        case "ui_expand":
            return await ControlTools.expand(args, store: store)
        case "ui_collapse":
            return await ControlTools.collapse(args, store: store)
        case "ui_drag":
            return await GestureTools.drag(args, store: store)
        case "ui_hold":
            return await GestureTools.hold(args)
        case "ui_move_relative":
            return GestureTools.moveRelative(args)
        case "draw_stroke":
            return await GestureTools.drawStroke(args)
        case "wait":
            return await WaitTool.run(args: args, providers: waitProviders())
        case "cursor_point":
            return OverlayTools.cursorPoint(args)
        case "draw_text":
            if args.has("x") || args.has("y") {
                // A point is a one-point subject in global display coordinates.
                return await OverlayTools.annotate(ToolArguments([
                    "action": "add_text", "text": arguments["text"] ?? "",
                    "x": arguments["x"] ?? NSNull(), "y": arguments["y"] ?? NSNull(), "w": 1, "h": 1,
                ]), store: store)
            }
            return OverlayTools.drawText(args)
        case "draw_mark":
            return OverlayTools.drawMark(args, store: store)
        case "ui_select_region":
            return await OverlayTools.selectRegion(args)
        case "overlay_numbers":
            return OverlayTools.overlayNumbers(args, store: store)
        case "overlay_annotate":
            return await OverlayTools.annotate(args, store: store)
        case "clear_marks":
            return OverlayTools.clearMarks()
        case "clipboard_get":
            return ClipboardTool.get()
        case "clipboard_set":
            do {
                let text = try args.requiredString("text", allowEmpty: true)
                return ClipboardTool.set(text)
            } catch let failure as ToolFailure {
                return ToolResults.failure(failure.code, failure.message)
            } catch {
                return ToolResults.failure(ToolErrorCode.badArguments, "Missing or invalid 'text'.")
            }
        case "shell_run":
            return await shellRun(args)
        case "file_scope_set":
            return await FileTools.scopeSet(args, scopes: fileScopes)
        case "file_list":
            return FileTools.list(args, scopes: fileScopes)
        case "file_read":
            return FileTools.read(args, scopes: fileScopes)
        case "file_open":
            return FileTools.open(args, scopes: fileScopes)
        case "file_copy":
            return await FileTools.copy(args, scopes: fileScopes)
        case "file_clipboard_set":
            return FileTools.clipboardSet(args, scopes: fileScopes)
        default:
            return ToolResult(ok: false, output: [:], error: ToolErrorCode.unknownTool)
        }
    }

    // MARK: - Observation and approvals

    /// Called by the coordinator when the shared hub reports a compact change.
    public func observationDidChange(_ state: ObservationState, change: ObservationChange) {
        lastObservedGeneration = state.generation
        let invalidates = change.invalidatesReferences || change == .exclusionChanged
        if invalidates || (store.isPopulated && store.generation != state.generation) {
            store.invalidate()
            OverlayBridge.shared.numberedTargetsHandler?([])
        }
    }

    /// Current target revision for approval binding.
    public func currentRevision() -> TargetRevision {
        currentRevision(from: synchronizeObservation())
    }

    private func currentRevision(from state: ObservationState) -> TargetRevision {
        TargetRevision(
            frontmostPID: state.frontmostPID,
            windowKey: state.windowKey,
            observationGeneration: state.generation,
            displayID: state.displayID,
            scale: state.scale
        )
    }

    private func synchronizeObservation() -> ObservationState {
        let state = hub.refreshObservation()
        lastObservedGeneration = state.generation
        if store.isPopulated, store.generation != state.generation {
            store.invalidate()
            OverlayBridge.shared.numberedTargetsHandler?([])
        }
        return state
    }

    /// Generic policy check shared by browser actions: approval binding plus
    /// generation stability across the asynchronous call.
    private func browserCall(
        name: String,
        arguments: [String: Any],
        observation: ObservationState,
        context: ToolExecutionContext?,
        operation: @escaping @MainActor () async -> ToolResult
    ) async -> ToolResult {
        if let failure = ActionPolicy.browserPrecondition(
            approval: context?.approval,
            name: name,
            arguments: arguments,
            current: currentRevision(from: observation)
        ) {
            return ToolResults.failure(failure.code, failure.message, extra: ["status": "target_changed"])
        }
        let before = observation.generation
        let result = await operation()
        if Task.isCancelled {
            return ToolResults.failure(ToolErrorCode.cancelled, "The browser action was cancelled.")
        }
        let mutating: Set<String> = [
            "browser_click", "browser_focus", "browser_type", "browser_select",
            "browser_scroll", "browser_tab_select",
        ]
        if result.ok, mutating.contains(name) {
            let after = hub.refreshObservation()
            if after.generation != before {
                return ToolResults.failure(
                    ToolErrorCode.targetChanged,
                    "The target window changed while the browser action ran. Take a fresh snapshot."
                )
            }
        }
        return result
    }

    // MARK: - screen_read / screen_shot

    private func screenRead(_ args: ToolArguments, observation: ObservationState) async -> ToolResult {
        do {
            let app = try args.optionalString("app")
            let title = try args.optionalString("title")
            let result = await reader.read(app: app, title: title, generation: observation.generation)
            if result.ok {
                // A fresh snapshot invalidates any numbered overlay targets.
                OverlayBridge.shared.numberedTargetsHandler?([])
            } else {
                store.invalidate()
            }
            return result
        } catch let failure as ToolFailure {
            store.invalidate()
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            store.invalidate()
            return ToolResults.failure(ToolErrorCode.failed, "The screen could not be read.")
        }
    }

    private func screenShot(_ args: ToolArguments) async -> ToolResult {
        var region: CGRect?
        if args.has("region") {
            guard let dictionary = args.dictionary("region") else {
                return ToolResults.failure(ToolErrorCode.badArguments, "'region' must be an object with x, y, w and h.")
            }
            let regionArgs = ToolArguments(dictionary)
            guard let x = regionArgs.number("x"),
                  let y = regionArgs.number("y"),
                  let w = regionArgs.number("w"),
                  let h = regionArgs.number("h"),
                  w > 0, h > 0, w <= 20_000, h <= 20_000,
                  abs(x) <= 1_000_000, abs(y) <= 1_000_000 else {
                return ToolResults.failure(ToolErrorCode.badArguments, "'region' needs positive x, y, w and h numbers.")
            }
            region = CGRect(x: x, y: y, width: w, height: h)
        }

        switch await ScreenCapture.capture(
            region: region,
            promptIfDenied: true,
            exclusions: hub.exclusions
        ) {
        case .failure(.blocked):
            return ToolResults.failure(
                ToolErrorCode.targetExcluded,
                "The target is excluded from observation or Secure Input is active. Nothing was captured."
            )
        case .failure(.permissionDenied):
            return ToolResults.failure(
                ToolErrorCode.screenRecordingDenied,
                "Screen Recording permission is off. Allow Mac in System Settings › Privacy & Security › Screen Recording."
            )
        case .failure(.noDisplay):
            return ToolResults.failure(ToolErrorCode.failed, "No display is available to capture.")
        case .failure(.failed(let message)):
            return ToolResults.failure(ToolErrorCode.failed, message)
        case .success(let captured):
            guard let data = ScreenCapture.jpegData(from: captured.image, quality: 0.7) else {
                return ToolResults.failure(ToolErrorCode.failed, "The screenshot could not be encoded.")
            }
            return ToolResults.success([
                "width": captured.width,
                "height": captured.height,
                "scale": Double(captured.scale),
                "mime": "image/jpeg",
                "image_base64": data.base64EncodedString(),
            ])
        }
    }

    // MARK: - wait providers

    private func waitProviders() -> WaitProviders {
        var providers = WaitProviders()
        providers.text = { [reader] in await reader.waitText() }
        providers.focused = { [reader] in await reader.waitFocused() }
        providers.fieldValue = { [reader] target in reader.waitFieldValue(target: target) }
        providers.windows = { WindowTools.waitWindows() }
        providers.regionSignature = { [weak self] region in
            guard let self else { return nil }
            let state = self.hub.refreshObservation()
            guard !state.excluded, !state.secureInputActive,
                  CGPreflightScreenCaptureAccess() else { return nil }
            switch await ScreenCapture.capture(
                region: region,
                promptIfDenied: false,
                exclusions: self.hub.exclusions
            ) {
            case .success(let captured):
                let boxed = UncheckedBox(captured.image)
                return await Task.detached(priority: .utility) {
                    ScreenSignature.from(cgImage: boxed.value)
                }.value
            default:
                return nil
            }
        }
        providers.generation = { [hub] in hub.refreshObservation().generation }
        providers.targetAllowed = { [hub] in
            let state = hub.refreshObservation()
            return !state.excluded && !state.secureInputActive
                && (state.accessibilityTrusted || state.screenRecordingAllowed)
        }
        return providers
    }

    // MARK: - shell_run

    private func shellRun(_ args: ToolArguments) async -> ToolResult {
        do {
            let command = try args.requiredString("command")
            var timeoutMs: Double?
            if args.has("timeout_ms") {
                guard let value = args.number("timeout_ms") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'timeout_ms' must be a number.")
                }
                timeoutMs = value
            }
            let result = await ShellRunner.run(command: command, timeoutMilliseconds: timeoutMs)
            if Task.isCancelled {
                return ToolResults.failure(ToolErrorCode.cancelled, "The command was cancelled.")
            }
            if result.launchFailed {
                return ToolResults.failure(ToolErrorCode.failed, "The shell could not be started.")
            }
            return ToolResults.success([
                "exit_code": Int(result.exitCode),
                "output": result.output,
                "timed_out": result.timedOut,
            ])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The command could not be run.")
        }
    }
}
