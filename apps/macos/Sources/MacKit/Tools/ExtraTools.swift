import CoreGraphics
import Foundation

// MARK: - Browser error mapping

/// Maps browser bridge failures onto stable protocol error codes and safe
/// messages. Never forwards page content or typed text.
public enum BrowserErrorMapping {
    public static let bridgeUnavailableMessage =
        "The browser bridge is not connected. Load the Mac Browser Bridge extension and allow access in Settings."

    public static func failure(for error: BrowserBridgeError) -> ToolFailure {
        switch error {
        case .transportUnavailable:
            return ToolFailure(ToolErrorCode.browserBridgeUnavailable, bridgeUnavailableMessage)
        case .requestFailed(_, _), .encodingFailed, .invalidResponse, .decodingFailed:
            return ToolFailure(
                ToolErrorCode.browserRequestFailed,
                "The browser request failed. Take a fresh browser snapshot and try again."
            )
        }
    }
}

// MARK: - MCP configuration

/// One configured MCP stdio server from `mcp.json`.
public struct MCPServerConfig: Equatable, Sendable {
    public let name: String
    public let command: String
    public let arguments: [String]
    public let environment: [String: String]

    public init(
        name: String,
        command: String,
        arguments: [String] = [],
        environment: [String: String] = [:]
    ) {
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
    }
}

public enum MCPConfigurationError: Error, Equatable, Sendable {
    case invalidJSON
    case invalidRoot
    case missingServers
    case invalidServer
    case invalidCommand
    case invalidArguments
    case invalidEnvironment
}

/// Pure parser for `~/Library/Application Support/Mac/mcp.json`.
///
/// Shape: `{"servers": {"name": {"command": string, "args"?: [string], "env"?: {string: string}}}}`.
/// Invalid entries are rejected rather than guessed at so a typo can never
/// launch the wrong command. Environment values are never logged or echoed.
public struct MCPConfiguration: Equatable, Sendable {
    public let servers: [String: MCPServerConfig]

    public init(servers: [String: MCPServerConfig] = [:]) {
        self.servers = servers
    }

    public static let defaultURL: URL = {
        let base: URL
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            base = support
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        }
        return base
            .appendingPathComponent("Mac", isDirectory: true)
            .appendingPathComponent("mcp.json", isDirectory: false)
    }()

    public func server(named name: String) -> MCPServerConfig? {
        servers[name]
    }

    public static func parse(data: Data) throws -> MCPConfiguration {
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw MCPConfigurationError.invalidJSON
        }
        guard let root = raw as? [String: Any] else {
            throw MCPConfigurationError.invalidRoot
        }
        guard let rawServers = root["servers"] else {
            throw MCPConfigurationError.missingServers
        }
        guard let serversObject = rawServers as? [String: Any] else {
            throw MCPConfigurationError.invalidServer
        }
        var servers: [String: MCPServerConfig] = [:]
        for (name, value) in serversObject {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, trimmedName == name else {
                throw MCPConfigurationError.invalidServer
            }
            guard let entry = value as? [String: Any] else {
                throw MCPConfigurationError.invalidServer
            }
            guard let command = entry["command"] as? String,
                  !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPConfigurationError.invalidCommand
            }
            var arguments: [String] = []
            if let rawArgs = entry["args"] {
                guard !(rawArgs is NSNull), let argList = rawArgs as? [Any] else {
                    throw MCPConfigurationError.invalidArguments
                }
                for item in argList {
                    guard let text = item as? String else {
                        throw MCPConfigurationError.invalidArguments
                    }
                    arguments.append(text)
                }
            }
            var environment: [String: String] = [:]
            if let rawEnv = entry["env"] {
                guard !(rawEnv is NSNull), let envObject = rawEnv as? [String: Any] else {
                    throw MCPConfigurationError.invalidEnvironment
                }
                for (key, item) in envObject {
                    guard !key.isEmpty, let text = item as? String else {
                        throw MCPConfigurationError.invalidEnvironment
                    }
                    environment[key] = text
                }
            }
            servers[name] = MCPServerConfig(
                name: name,
                command: command,
                arguments: arguments,
                environment: environment
            )
        }
        return MCPConfiguration(servers: servers)
    }

    /// Reads the configuration file. A missing file is an empty
    /// configuration; invalid content throws so the caller can report a
    /// structural failure without echoing the file.
    public static func load(from url: URL = MCPConfiguration.defaultURL) throws -> MCPConfiguration {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return MCPConfiguration()
        }
        let data = try Data(contentsOf: url)
        return try parse(data: data)
    }
}

// MARK: - MCP error mapping

/// Stable safe mapping for MCP failures. Server messages can carry page or
/// tool content, so they are never forwarded to the model or logs.
public enum MCPErrorMapping {
    public static func failure(for error: Error) -> ToolFailure {
        if let mcp = error as? MCPError {
            switch mcp {
            case .notStarted:
                return ToolFailure(ToolErrorCode.mcpFailed, "The MCP server is not running.")
            case .processFailed:
                return ToolFailure(
                    ToolErrorCode.mcpFailed,
                    "The MCP server could not be started or stopped unexpectedly."
                )
            case .timeout:
                return ToolFailure(ToolErrorCode.mcpFailed, "The MCP server timed out.")
            case .badResponse:
                return ToolFailure(ToolErrorCode.mcpFailed, "The MCP server returned an invalid response.")
            case .rpcError(_, _):
                return ToolFailure(ToolErrorCode.mcpFailed, "The MCP server returned an error.")
            }
        }
        if error is CancellationError {
            return ToolFailure(ToolErrorCode.mcpFailed, "The MCP call was cancelled.")
        }
        return ToolFailure(ToolErrorCode.mcpFailed, "The MCP call failed.")
    }
}

// MARK: - Skills formatting

/// Formats saved skills for the model and for structured results. Bounds are
/// fixed: at most 20 skills, each with at most 40 steps.
public enum SkillsTools {
    public static let maxSkills = 20
    public static let maxSteps = 40
    public static let textLimit = 16_000

    public static func capped(_ skills: [Skill]) -> [Skill] {
        skills.prefix(maxSkills).map { skill in
            var copy = skill
            if copy.steps.count > maxSteps {
                copy.steps = Array(copy.steps.prefix(maxSteps))
            }
            return copy
        }
    }

    public static func payload(_ skills: [Skill]) -> (text: String, skills: [[String: Any]]) {
        let cappedSkills = capped(skills)
        let mapped: [[String: Any]] = cappedSkills.map { skill in
            let steps: [[String: Any]] = skill.steps.map { step in
                var item: [String: Any] = [
                    "op": step.op,
                    "label": step.label,
                    "arguments": step.arguments,
                ]
                if let expect = step.expect, !expect.isEmpty {
                    item["expect"] = expect
                }
                return item
            }
            return [
                "name": skill.name,
                "summary": skill.summary,
                "steps": steps,
            ]
        }
        let text = OutputCapper.cap(formatText(cappedSkills), limit: textLimit)
        return (text, mapped)
    }

    public static func formatText(_ skills: [Skill]) -> String {
        let cappedSkills = capped(skills)
        guard !cappedSkills.isEmpty else { return "No saved skills." }
        var blocks: [String] = []
        for skill in cappedSkills {
            let name = clean(skill.name, limit: 80)
            let summary = clean(skill.summary, limit: 160)
            var header = "Skill \"\(name)\""
            if !summary.isEmpty {
                header += " — \(summary)"
            }
            var lines = [header]
            for (index, step) in skill.steps.enumerated() {
                var line = "\(index + 1). \(clean(step.op, limit: 60)):"
                let label = clean(step.label, limit: 120)
                if !label.isEmpty {
                    line += " \(label)"
                }
                let arguments = step.arguments.keys.sorted().map { key in
                    "\(key)=\(argumentText(step.arguments[key] ?? ""))"
                }
                if !arguments.isEmpty {
                    line += " " + arguments.joined(separator: " ")
                }
                lines.append(line)
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func clean(_ raw: String, limit: Int) -> String {
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard limit > 0, collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)) + "…"
    }

    private static func argumentText(_ raw: String) -> String {
        let value = clean(raw, limit: 120)
        guard !value.isEmpty else { return "\"\"" }
        if value.contains(where: { $0.isWhitespace }) || value.contains("\"") {
            let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        return value
    }
}

// MARK: - Tool execution

/// Handlers for the screen memory, zoom, context digest, browser bridge,
/// skills and MCP tools. Every handler validates its arguments before
/// touching system state; results use the protocol shapes.
@MainActor
public enum ExtraTools {
    public nonisolated static let mcpTextLimit = 16_000

    // MARK: Screen memory

    public static func screenRecall(_ args: ToolArguments) async -> ToolResult {
        do {
            let raw = try args.requiredString("query")
            let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                throw ToolFailure(ToolErrorCode.badArguments, "'query' must not be empty.")
            }
            let text = await ScreenMemoryManager.shared.recall(query: query)
            return ToolResults.success(["text": text])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "Screen memory could not be searched.")
        }
    }

    // MARK: Screen zoom

    public static func screenZoom(
        _ args: ToolArguments,
        exclusions: PrivacyExclusions = PrivacyExclusions()
    ) async -> ToolResult {
        do {
            let x = try args.requiredNumber("x")
            let y = try args.requiredNumber("y")
            let w = try args.requiredNumber("w")
            let h = try args.requiredNumber("h")
            guard w > 0, h > 0, w <= 20_000, h <= 20_000,
                  abs(x) <= 1_000_000, abs(y) <= 1_000_000 else {
                throw ToolFailure(
                    ToolErrorCode.badArguments,
                    "'x', 'y', 'w' and 'h' must describe a positive region on screen."
                )
            }
            let zoom: Int
            if args.has("zoom") {
                guard let rawZoom = args.number("zoom"),
                      rawZoom == rawZoom.rounded(),
                      rawZoom >= 1, rawZoom <= 4 else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'zoom' must be 1, 2, 3 or 4.")
                }
                zoom = Int(rawZoom)
            } else {
                zoom = 2
            }
            // PerceptionHub.captureZoom is fixed at 2x and returns only JPEG
            // data, so capture directly to honor 1...4 and report exact geometry.
            let region = CGRect(x: x, y: y, width: w, height: h)
            switch await ScreenCapture.capture(region: region, promptIfDenied: true, exclusions: exclusions) {
            case .failure(.permissionDenied):
                return ToolResults.failure(
                    ToolErrorCode.screenRecordingDenied,
                    "Screen Recording permission is off. Allow Mac in System Settings › Privacy & Security › Screen Recording."
                )
            case .failure(.blocked):
                return ToolResults.failure(
                    ToolErrorCode.targetExcluded,
                    "The target is excluded from observation or Secure Input is active. Nothing was captured."
                )
            case .failure(.noDisplay):
                return ToolResults.failure(ToolErrorCode.failed, "No display is available to capture.")
            case .failure(.failed(let message)):
                return ToolResults.failure(ToolErrorCode.failed, message)
            case .success(let captured):
                guard let zoomed = PerceptionGeometry.zoom(captured.image, factor: zoom) else {
                    return ToolResults.failure(ToolErrorCode.failed, "The screen region could not be zoomed.")
                }
                guard let data = PerceptionGeometry.jpegData(zoomed, quality: 0.75) else {
                    return ToolResults.failure(ToolErrorCode.failed, "The zoomed capture could not be encoded.")
                }
                let requested = region.standardized
                let effective = requested.intersection(captured.displayFrame)
                let origin = effective.isNull || effective.isEmpty ? requested.origin : effective.origin
                return ToolResults.success([
                    "width": zoomed.width,
                    "height": zoomed.height,
                    "scale": Double(captured.scale),
                    "mime": "image/jpeg",
                    "image_base64": data.base64EncodedString(),
                    "origin": [
                        "x": Double(origin.x),
                        "y": Double(origin.y),
                    ],
                ])
            }
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.failed, "The screen region could not be captured.")
        }
    }

    // MARK: Context digest

    public static func contextDigest(hub: PerceptionHub) async -> ToolResult {
        let text = await hub.digest()
        return ToolResults.success(["text": text])
    }

    // MARK: Browser bridge

    public static func browserSnapshot() async -> ToolResult {
        do {
            let text = try await BrowserBridgeService.shared.snapshotFormatted()
            guard let snapshot = BrowserBridgeService.shared.latestSnapshot else {
                return ToolResults.failure(
                    ToolErrorCode.browserRequestFailed,
                    "The browser did not return a snapshot."
                )
            }
            let elements: [[String: Any]] = snapshot.elements.map { element in
                [
                    "ref": element.ref,
                    "role": element.role,
                    "name": element.name,
                ]
            }
            return ToolResults.success([
                "text": text,
                "url": snapshot.url,
                "title": snapshot.title,
                "elements": elements,
            ])
        } catch let error as BrowserBridgeError {
            let failure = BrowserErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            let failure = BrowserErrorMapping.failure(for: .invalidResponse)
            return ToolResults.failure(failure.code, failure.message)
        }
    }

    public static func browserClick(_ args: ToolArguments) async -> ToolResult {
        do {
            let ref = try requiredRef(args, key: "ref")
            return await browserCommand(.click(ref: ref))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_click.")
        }
    }

    public static func browserFocus(_ args: ToolArguments) async -> ToolResult {
        do {
            let ref = try requiredRef(args, key: "ref")
            return await browserCommand(.focus(ref: ref))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_focus.")
        }
    }

    public static func browserType(_ args: ToolArguments) async -> ToolResult {
        do {
            let ref: Int? = args.has("ref") ? try requiredRef(args, key: "ref") : nil
            guard let text = args.string("text") else {
                throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid 'text'.")
            }
            var replace = false
            if args.has("replace") {
                guard let value = args.bool("replace") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'replace' must be a boolean.")
                }
                replace = value
            }
            return await browserCommand(.type(ref: ref, text: text, replace: replace))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_type.")
        }
    }

    public static func browserSelect(_ args: ToolArguments) async -> ToolResult {
        do {
            let ref = try requiredRef(args, key: "ref")
            let option = try args.requiredString("option")
            return await browserCommand(.select(ref: ref, option: option))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_select.")
        }
    }

    public static func browserScroll(_ args: ToolArguments) async -> ToolResult {
        do {
            let dx = try args.optionalNumber("dx") ?? 0
            let dy = try args.optionalNumber("dy") ?? 400
            return await browserCommand(.scroll(dx: dx, dy: dy))
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_scroll.")
        }
    }

    public static func browserTabs() -> ToolResult {
        let tabs = BrowserTabs.listTabs()
        let text = BrowserTabs.digest(tabs: tabs)
        let payload: [[String: Any]] = tabs.map { tab in
            [
                "app": tab.appName,
                "window": tab.windowTitle,
                "title": tab.tabTitle,
                "selected": tab.isSelected,
            ]
        }
        return ToolResults.success(["text": text, "tabs": payload])
    }

    public static func browserTabSelect(_ args: ToolArguments) async -> ToolResult {
        do {
            let title = try args.requiredString("title")
            let app = try args.optionalString("app") ?? ""
            let selected = await BrowserTabs.selectTab(appName: app, tabTitleContains: title)
            guard selected else {
                return ToolResults.failure(
                    ToolErrorCode.targetNotFound,
                    "No browser tab matched that title. List the tabs and try again."
                )
            }
            return ToolResults.success(["selected": true])
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_tab_select.")
        }
    }

    private static func browserCommand(_ command: DOMCommand) async -> ToolResult {
        do {
            let response = try await BrowserBridgeService.shared.command(command)
            guard response.ok else {
                return ToolResults.failure(
                    ToolErrorCode.browserRequestFailed,
                    "The browser could not complete the request. Take a fresh snapshot and try again."
                )
            }
            return ToolResults.success(["ok": true])
        } catch let error as BrowserBridgeError {
            let failure = BrowserErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            let failure = BrowserErrorMapping.failure(for: .invalidResponse)
            return ToolResults.failure(failure.code, failure.message)
        }
    }

    private static func requiredRef(_ args: ToolArguments, key: String) throws -> Int {
        guard args.has(key) else {
            throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid '\(key)'.")
        }
        guard let value = args.number(key),
              value == value.rounded(),
              let ref = Int(exactly: value),
              ref >= 1 else {
            throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a positive integer.")
        }
        return ref
    }

    // MARK: Skills

    public static func skillsList() -> ToolResult {
        let payload = SkillsTools.payload(SkillStore.shared.list())
        return ToolResults.success(["text": payload.text, "skills": payload.skills])
    }

    // MARK: MCP

    /// Runs off the main actor so reading the config and waiting on the
    /// server never blocks the UI.
    public nonisolated static func mcpCall(_ args: ToolArguments) async -> ToolResult {
        let serverName: String
        let toolName: String
        var callArguments: [String: Any] = [:]
        do {
            serverName = try args.requiredString("server")
            toolName = try args.requiredString("tool")
            if args.has("arguments") {
                guard let dictionary = args.dictionary("arguments") else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'arguments' must be an object.")
                }
                callArguments = dictionary
            }
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for mcp_call.")
        }

        let configuration: MCPConfiguration
        do {
            configuration = try MCPConfiguration.load()
        } catch {
            return ToolResults.failure(
                ToolErrorCode.mcpFailed,
                "The MCP configuration could not be read."
            )
        }
        guard let server = configuration.server(named: serverName) else {
            return ToolResults.failure(
                ToolErrorCode.mcpServerNotConfigured,
                "That MCP server is not configured."
            )
        }

        let client = MCPClient(
            command: server.command,
            arguments: server.arguments,
            environment: server.environment
        )
        do {
            try await client.start()
        } catch {
            await client.stop()
            let failure = MCPErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        }

        do {
            let result = try await client.callTool(name: toolName, arguments: callArguments)
            await client.stop()
            let text: String
            if let value = result.output["text"] as? String {
                text = value
            } else if let values = result.output["text"] as? [String] {
                text = values.joined(separator: "\n")
            } else {
                text = ""
            }
            let capped = OutputCapper.cap(text, limit: mcpTextLimit)
            return ToolResults.success(["ok": result.ok, "text": capped])
        } catch {
            await client.stop()
            let failure = MCPErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        }
    }
}
