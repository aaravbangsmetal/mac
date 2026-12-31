import AppKit
import Foundation

/// Executes every tool in the catalog. Decisions belong to the engine; this
/// type only performs the requested local action and returns a protocol-shaped
/// result. Nothing here logs screen content, typed text, clipboard or output.
@MainActor
public final class ToolRegistry: ToolExecuting {
    public let store: ElementStore
    private let reader: ScreenReader
    private let ui: UITools
    private var hub: PerceptionHub?

    public init() {
        let store = ElementStore()
        self.store = store
        self.reader = ScreenReader(store: store)
        self.ui = UITools(store: store)
    }

    public func execute(name: String, arguments: [String: Any]) async -> ToolResult {
        let args = ToolArguments(arguments)
        switch name {
        case "screen_read":
            return await screenRead(args)
        case "screen_shot":
            return await screenShot(args)
        case "screen_recall":
            return await ExtraTools.screenRecall(args)
        case "screen_zoom":
            return await ExtraTools.screenZoom(args)
        case "context_digest":
            return await ExtraTools.contextDigest(hub: perceptionHub())
        case "browser_snapshot":
            return await ExtraTools.browserSnapshot()
        case "browser_click":
            return await ExtraTools.browserClick(args)
        case "browser_focus":
            return await ExtraTools.browserFocus(args)
        case "browser_type":
            return await ExtraTools.browserType(args)
        case "browser_select":
            return await ExtraTools.browserSelect(args)
        case "browser_scroll":
            return await ExtraTools.browserScroll(args)
        case "browser_tabs":
            return ExtraTools.browserTabs()
        case "browser_tab_select":
            return await ExtraTools.browserTabSelect(args)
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
            return await ExtraTools.mcpCall(args)
        case "app_open":
            return await AppTools.open(args)
        case "open_url":
            return AppTools.openURL(args)
        case "window_list":
            return WindowTools.list()
        case "window_focus":
            return await WindowTools.focus(args)
        case "window_arrange":
            return await WindowTools.arrange(args)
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
            return ui.scroll(args)
        case "ui_move":
            return ui.move(args)
        case "wait":
            let provider: @MainActor () async -> String = { [reader] in
                await reader.quickText()
            }
            return await WaitTool.run(args: args, textProvider: provider)
        case "cursor_point":
            return OverlayTools.cursorPoint(args)
        case "draw_text":
            return OverlayTools.drawText(args)
        case "draw_mark":
            return OverlayTools.drawMark(args, store: store)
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
        default:
            return ToolResult(ok: false, output: [:], error: ToolErrorCode.unknownTool)
        }
    }

    // MARK: - screen_read / screen_shot

    private func screenRead(_ args: ToolArguments) async -> ToolResult {
        do {
            let app = try args.optionalString("app")
            let title = try args.optionalString("title")
            return await reader.read(app: app, title: title)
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

        switch await ScreenCapture.capture(region: region, promptIfDenied: true) {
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

    /// Structural summaries use a hub without starting its observers.
    private func perceptionHub() -> PerceptionHub {
        if let hub { return hub }
        let created = PerceptionHub()
        hub = created
        return created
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
