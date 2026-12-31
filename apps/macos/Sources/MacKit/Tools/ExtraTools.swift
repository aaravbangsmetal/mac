import AppKit
import CoreFoundation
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
        case .requestFailed(let code, _):
            return ToolFailure(ToolErrorCode.browserRequestFailed, message(forCode: code))
        case .encodingFailed, .invalidResponse, .decodingFailed:
            return ToolFailure(ToolErrorCode.browserRequestFailed, message(forCode: "invalid_response"))
        }
    }

    /// Maps a structural bridge code to a safe message. Extension messages are
    /// never forwarded verbatim, so no page content can reach the model here.
    public static func message(forCode code: String) -> String {
        switch code {
        case "page_changed":
            return "The page changed. Take a fresh browser snapshot."
        case "stale_ref":
            return "These references are from an older snapshot. Take a fresh browser snapshot."
        case "unknown_ref":
            return "Unknown element ref. Take a fresh browser snapshot."
        case "snapshot_required":
            return "Take a browser_snapshot before acting on the page."
        case "element_disabled":
            return "The element is disabled."
        case "element_hidden", "element_not_visible":
            return "The element is not visible."
        case "protected_field", "secure_field":
            return "Protected fields cannot be changed."
        case "no_focus":
            return "No editable element is focused. Take a fresh snapshot and target an element by ref."
        case "option_not_found":
            return "No option matches that value or label."
        case "unsupported_element":
            return "That element does not support this action."
        case "unsupported_page":
            return "This page does not allow extension scripts."
        case "no_active_tab":
            return "No active browser tab."
        case "content_unavailable":
            return "The page did not respond. Reload the tab and try again."
        case "unsupported_method":
            return "The browser bridge does not support this action."
        case "bridge_timeout":
            return "The browser did not respond in time."
        case "bad_params", "bad_request":
            return "The browser rejected the request arguments."
        default:
            return "The browser request failed. Take a fresh browser snapshot and try again."
        }
    }
}

// MARK: - MCP configuration

/// One configured MCP stdio server from `mcp.json`.
public struct MCPServerConfig: Equatable, Sendable {
    public static let defaultTimeoutMs = 10_000
    public static let maxTimeoutMs = 60_000
    public static let minTimeoutMs = 100

    public let name: String
    public let command: String
    public let arguments: [String]
    public let environment: [String: String]
    /// Configured per-request timeout in milliseconds; nil uses the 10 s default.
    public let timeoutMs: Int?
    public let disabled: Bool

    public init(
        name: String,
        command: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        timeoutMs: Int? = nil,
        disabled: Bool = false
    ) {
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.timeoutMs = timeoutMs
        self.disabled = disabled
    }

    /// The configured timeout after defaults and the 60 s cap.
    public var effectiveTimeoutMs: Int {
        let raw = timeoutMs ?? Self.defaultTimeoutMs
        return min(max(raw, Self.minTimeoutMs), Self.maxTimeoutMs)
    }

    public var timeoutSeconds: TimeInterval {
        Double(effectiveTimeoutMs) / 1000.0
    }

    /// Only the command's file name is ever shown outside the launcher.
    public var commandName: String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slash = trimmed.lastIndex(of: "/") else { return trimmed }
        let base = trimmed[trimmed.index(after: slash)...]
        return base.isEmpty ? trimmed : String(base)
    }

    /// Environment variable names only; values never leave the launcher.
    public var environmentKeys: [String] {
        environment.keys.sorted()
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
    case invalidTimeout
    case invalidDisabled
}

/// Pure parser for `~/Library/Application Support/Mac/mcp.json`.
///
/// Shape: `{"servers": {"name": {"command": string, "args"?: [string], "env"?: {string: string}, "timeoutMs"?: number, "disabled"?: boolean}}}`.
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
            var timeoutMs: Int?
            if let rawTimeout = entry["timeoutMs"] {
                guard !(rawTimeout is NSNull),
                      let number = rawTimeout as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    throw MCPConfigurationError.invalidTimeout
                }
                let value = number.doubleValue
                guard value.isFinite, value > 0 else {
                    throw MCPConfigurationError.invalidTimeout
                }
                let capped = min(value.rounded(), Double(MCPServerConfig.maxTimeoutMs))
                timeoutMs = Int(capped)
            }
            var disabled = false
            if let rawDisabled = entry["disabled"] {
                guard !(rawDisabled is NSNull),
                      let number = rawDisabled as? NSNumber,
                      CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw MCPConfigurationError.invalidDisabled
                }
                disabled = number.boolValue
            }
            servers[name] = MCPServerConfig(
                name: name,
                command: command,
                arguments: arguments,
                environment: environment,
                timeoutMs: timeoutMs,
                disabled: disabled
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

    /// Detail payload for `skills_get`: the saved skill with its placeholders.
    /// Building this never runs any step.
    public static func detailPayload(_ skill: Skill) -> [String: Any] {
        let steps: [[String: Any]] = skill.steps.prefix(maxSteps).map { step in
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
            "found": true,
            "name": skill.name,
            "summary": skill.summary,
            "parameters": SkillParameters.placeholders(in: skill),
            "steps": steps,
            "text": OutputCapper.cap(formatText([skill]), limit: textLimit),
        ]
    }

    public static func notFoundPayload(name: String) -> [String: Any] {
        [
            "found": false,
            "name": String(name.prefix(80)),
            "summary": "",
            "parameters": [String](),
            "steps": [[String: Any]](),
            "text": "Skill not found.",
        ]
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
            let snapshot = try await BrowserBridgeService.shared.refreshSnapshot()
            let text = DOMFormatter.format(snapshot)
            let elements: [[String: Any]] = snapshot.elements.map { element in
                var item: [String: Any] = [
                    "ref": element.ref,
                    "role": element.role,
                    "name": element.name,
                    "visible": element.visible,
                    "disabled": element.disabled,
                ]
                if element.secure == true {
                    item["secure"] = true
                }
                if element.protectedField == true {
                    item["protected"] = true
                }
                return item
            }
            var output: [String: Any] = [
                "text": text,
                "url": snapshot.url,
                "title": snapshot.title,
                "snapshotId": snapshot.snapshotId,
                "elements": elements,
            ]
            if let tabId = snapshot.tabId {
                output["tabId"] = tabId
            }
            if let documentId = snapshot.documentId {
                output["documentId"] = documentId
            }
            return ToolResults.success(output)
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
            return await browserAction { identity in
                .click(BrowserExpected(identity: identity, ref: ref))
            }
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_click.")
        }
    }

    public static func browserFocus(_ args: ToolArguments) async -> ToolResult {
        do {
            let ref = try requiredRef(args, key: "ref")
            return await browserAction { identity in
                .focus(BrowserExpected(identity: identity, ref: ref))
            }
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
            return await browserAction { identity in
                .type(BrowserExpected(identity: identity, ref: ref), text: text, replace: replace)
            }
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
            return await browserAction { identity in
                .select(BrowserExpected(identity: identity, ref: ref), option: option)
            }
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
            return await browserAction { identity in
                .scroll(expected: BrowserExpected(identity: identity), dx: dx, dy: dy)
            }
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_scroll.")
        }
    }

    public static func browserWait(_ args: ToolArguments) async -> ToolResult {
        do {
            var timeoutMs: Int?
            if args.has("timeout_ms") {
                guard let value = args.number("timeout_ms"),
                      value >= 1, value <= 10000, value == value.rounded() else {
                    throw ToolFailure(
                        ToolErrorCode.badArguments,
                        "'timeout_ms' must be a whole number from 1 to 10000."
                    )
                }
                timeoutMs = Int(value)
            }
            var stableMs: Int?
            if args.has("stable_ms") {
                guard let value = args.number("stable_ms"),
                      value >= 0, value <= 10000, value == value.rounded() else {
                    throw ToolFailure(
                        ToolErrorCode.badArguments,
                        "'stable_ms' must be a whole number from 0 to 10000."
                    )
                }
                stableMs = Int(value)
            }
            func optionalText(_ key: String) throws -> String? {
                guard args.has(key) else { return nil }
                guard let value = args.string(key), !value.isEmpty else {
                    throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a non-empty string.")
                }
                return value
            }
            let expectText = try optionalText("expect_text")
            let goneText = try optionalText("gone_text")
            let expectURL = try optionalText("expect_url_contains")
            let request = BrowserWaitRequest(
                expected: BrowserBridgeService.shared.currentIdentity,
                timeoutMs: timeoutMs,
                expectText: expectText,
                goneText: goneText,
                expectURLContains: expectURL,
                stableMs: stableMs
            )
            guard request.hasCondition else {
                throw ToolFailure(
                    ToolErrorCode.badArguments,
                    "'browser_wait' needs expect_text, gone_text, expect_url_contains or stable_ms."
                )
            }
            let result = try await BrowserBridgeService.shared.performWait(request)
            var output: [String: Any] = [
                "status": result.status,
                "waited_ms": result.waitedMs,
            ]
            if let tabId = result.tabId {
                output["tabId"] = tabId
            }
            if let documentId = result.documentId {
                output["documentId"] = documentId
            }
            if let snapshotId = result.snapshotId {
                output["snapshotId"] = snapshotId
            }
            if let url = result.url {
                output["url"] = url
            }
            return ToolResults.success(output)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch let error as BrowserBridgeError {
            let failure = BrowserErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            let failure = BrowserErrorMapping.failure(for: .invalidResponse)
            return ToolResults.failure(failure.code, failure.message)
        }
    }

    public static func browserStatus() async -> ToolResult {
        let status = await BrowserBridgeService.shared.status()
        var output: [String: Any] = [
            "hostRegistered": status.hostRegistered,
            "hostRunning": status.hostRunning,
            "connected": status.connected,
            "activePage": status.activePage,
        ]
        if let version = status.version {
            output["version"] = version
        }
        if let error = status.error {
            output["error"] = error
        }
        return ToolResults.success(output)
    }

    public static func browserTabs() -> ToolResult {
        let issued = BrowserTabs.tabsWithReferences()
        let text = TabLogic.referenceDigest(issued)
        let payload: [[String: Any]] = issued.map { entry in
            [
                "ref": entry.reference,
                "app": entry.tab.appName,
                "window": entry.tab.windowTitle,
                "title": entry.tab.tabTitle,
                "selected": entry.tab.isSelected,
            ]
        }
        return ToolResults.success(["text": text, "tabs": payload])
    }

    public static func browserTabSelect(_ args: ToolArguments) async -> ToolResult {
        do {
            let rawReference = try args.optionalString("ref")
            let reference = rawReference?.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawReference != nil, reference?.isEmpty != false {
                throw ToolFailure(ToolErrorCode.badArguments, "Invalid arguments for browser_tab_select.")
            }
            let rawTitle = try args.optionalString("title")
            let title = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTitle != nil, title?.isEmpty != false {
                throw ToolFailure(ToolErrorCode.badArguments, "Invalid arguments for browser_tab_select.")
            }
            let app = try args.optionalString("app") ?? ""
            let rawWindow = try args.optionalString("window")
            let window = rawWindow?.trimmingCharacters(in: .whitespacesAndNewlines)
            let windowFilter = (window?.isEmpty == false) ? window : nil
            guard reference != nil || title != nil else {
                throw ToolFailure(ToolErrorCode.badArguments, "Invalid arguments for browser_tab_select.")
            }

            let service = BrowserBridgeService.shared
            let report: TabSelectionResult
            if let reference {
                report = await BrowserTabs.selectTab(reference: reference)
            } else {
                report = await BrowserTabs.selectTabWithRecovery(
                    appName: app,
                    tabTitleContains: title ?? "",
                    windowTitleContains: windowFilter,
                    maxAttempts: 3
                )
            }

            // A target was attempted (or the tab may already have moved), so
            // the previous page identity is no longer trustworthy.
            if report.tab != nil {
                service.invalidateForTabChange()
            }

            if let failure = report.failure {
                switch failure {
                case .accessibilityUnavailable:
                    return ToolResults.failure(
                        ToolErrorCode.accessibilityDenied,
                        "Accessibility access is needed to select browser tabs."
                    )
                case .targetNotFound:
                    let message = reference != nil
                        ? "No browser tab matched that reference. List the tabs and try again."
                        : "No browser tab matched that title. List the tabs and try again."
                    return ToolResults.failure(ToolErrorCode.targetNotFound, message)
                case .notSelected:
                    return ToolResults.failure(
                        ToolErrorCode.targetNotFound,
                        "No browser tab could be selected. List the tabs and try again."
                    )
                case .notFocused:
                    break
                }
            }

            var output: [String: Any] = [
                "selected": report.selected,
                "focused": report.focused,
                "verified": false,
            ]
            guard report.selected else {
                return ToolResults.failure(
                    ToolErrorCode.targetNotFound,
                    "No browser tab could be selected. List the tabs and try again."
                )
            }
            guard report.focused, let grounded = report.tab else {
                output["reason"] = "focus_unverified"
                if report.attempts > 1 { output["attempts"] = report.attempts }
                return ToolResults.success(output)
            }

            var activeReport = report
            var totalAttempts = report.attempts
            var targetTab = grounded
            var verified = false
            var reason = "identity_unverified"
            let maxVerificationAttempts = 2
            verificationLoop: for attempt in 1...maxVerificationAttempts {
                if attempt > 1 {
                    // Re-ground and re-focus the same tab before trying the
                    // snapshot again; the browser may have raced the first focus.
                    let recovered = await BrowserTabs.selectTab(grounding: targetTab, maxAttempts: 2)
                    activeReport = recovered
                    totalAttempts += recovered.attempts
                    if let refreshedTab = recovered.tab { targetTab = refreshedTab }
                    output["selected"] = recovered.selected
                    output["focused"] = recovered.focused
                    guard recovered.verified else {
                        reason = "focus_unverified"
                        service.invalidateForTabChange()
                        break verificationLoop
                    }
                }

                let snapshot: DOMSnapshot
                do {
                    snapshot = try await service.refreshSnapshot()
                } catch let error as BrowserBridgeError {
                    service.invalidateForTabChange()
                    if case .transportUnavailable = error {
                        reason = "bridge_unavailable"
                        break verificationLoop
                    }
                    reason = "snapshot_unavailable"
                    if TabLogic.shouldRetryIdentityVerification(
                        .titleMismatch,
                        attempt: attempt,
                        maxAttempts: maxVerificationAttempts
                    ) {
                        continue verificationLoop
                    }
                    break verificationLoop
                } catch {
                    service.invalidateForTabChange()
                    reason = "snapshot_unavailable"
                    if TabLogic.shouldRetryIdentityVerification(
                        .titleMismatch,
                        attempt: attempt,
                        maxAttempts: maxVerificationAttempts
                    ) {
                        continue verificationLoop
                    }
                    break verificationLoop
                }

                var verdict = TabLogic.verifySnapshotIdentity(
                    snapshot: snapshot,
                    expectedTabTitle: targetTab.tabTitle
                )
                if verdict == .verified,
                   let probe = await service.probeActiveTab() {
                    if probe.tabId != snapshot.tabId {
                        verdict = .tabChanged
                    } else if probe.windowFocused == false {
                        verdict = .windowUnfocused
                    }
                }

                switch verdict {
                case .verified:
                    verified = true
                    output["verified"] = true
                    if let tabId = snapshot.tabId { output["tabId"] = tabId }
                    if let documentId = snapshot.documentId { output["documentId"] = documentId }
                    output["snapshotId"] = snapshot.snapshotId
                    break verificationLoop
                case .missingIdentity:
                    service.invalidateForTabChange()
                    reason = "identity_unavailable"
                    break verificationLoop
                case .titleMismatch, .windowUnfocused, .tabChanged:
                    service.invalidateForTabChange()
                    switch verdict {
                    case .windowUnfocused:
                        reason = "window_unfocused"
                    case .tabChanged:
                        reason = "tab_changed"
                    default:
                        reason = "identity_mismatch"
                    }
                    guard TabLogic.shouldRetryIdentityVerification(
                        verdict,
                        attempt: attempt,
                        maxAttempts: maxVerificationAttempts
                    ) else {
                        break verificationLoop
                    }
                    continue verificationLoop
                }
            }

            if !verified {
                service.invalidateForTabChange()
                output["verified"] = false
                output["reason"] = reason
            }
            if totalAttempts > 1 { output["attempts"] = totalAttempts }
            if activeReport.recovered || (verified && totalAttempts > 1) { output["recovered"] = true }
            return ToolResults.success(output)
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Invalid arguments for browser_tab_select.")
        }
    }

    /// Sends an action bound to the current snapshot identity. Without a
    /// snapshot this checks the bridge first so an unavailable bridge still
    /// reports `browser_bridge_unavailable` rather than a snapshot error.
    private static func browserAction(_ make: (BrowserIdentity) -> DOMCommand) async -> ToolResult {
        let service = BrowserBridgeService.shared
        do {
            guard let identity = service.currentIdentity else {
                let status = await service.status(hostRegistered: false)
                if !status.hostRunning || !status.connected {
                    let failure = BrowserErrorMapping.failure(for: .transportUnavailable)
                    return ToolResults.failure(failure.code, failure.message)
                }
                return ToolResults.failure(
                    ToolErrorCode.browserRequestFailed,
                    "Take a browser_snapshot before acting on the page."
                )
            }
            let observation = try await service.performAction(make(identity))
            var output: [String: Any] = [
                "ok": true,
                "changed": observation.changed,
                "snapshotId": observation.snapshotId,
                "documentId": observation.documentId,
                "tabId": observation.tabId ?? identity.tabId,
            ]
            if observation.navigated == true {
                output["navigated"] = true
            }
            if let url = observation.url {
                output["url"] = url
            }
            return ToolResults.success(output)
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

    /// Looks up one saved skill and returns its steps and placeholders without
    /// executing anything. `skills_run` and `skill.invoke` are interpreted by
    /// the engine so every step passes through the safety gate.
    public static func skillsGet(_ args: ToolArguments) throws -> ToolResult {
        let raw = try args.requiredString("name")
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ToolFailure(ToolErrorCode.badArguments, "'name' must not be empty.")
        }
        guard let skill = SkillStore.shared.find(named: name) else {
            return ToolResults.success(SkillsTools.notFoundPayload(name: name))
        }
        return ToolResults.success(SkillsTools.detailPayload(skill))
    }

    // MARK: Notes and checkpoints

    /// Returns the note saved for the current frontmost app only. The note is
    /// user-authored context and is framed as untrusted data for the model.
    public static func notesGet(_ args: ToolArguments) throws -> ToolResult {
        let requested = try args.optionalString("app")
        let frontmost = NSWorkspace.shared.frontmostApplication?.localizedName
        guard let app = NotesTools.deliveryApp(requested: requested, frontmost: frontmost) else {
            if let requested, !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ToolFailure(
                    ToolErrorCode.badArguments,
                    "App notes are only available for the frontmost app."
                )
            }
            throw ToolFailure(ToolErrorCode.failed, "No frontmost app is available for app notes.")
        }
        let store = NotesStore.shared
        let note = store.retrievableNote(for: app)
        return ToolResults.success(NotesTools.payload(
            app: app,
            note: note,
            retrievalEnabled: store.retrievalEnabled
        ))
    }

    public static func checkpointsList() -> ToolResult {
        let payload = CheckpointTools.listPayload(TaskCheckpointStore.shared.retrievable())
        return ToolResults.success(["text": payload.text, "checkpoints": payload.items])
    }

    public static func checkpointsGet(_ args: ToolArguments) throws -> ToolResult {
        let raw = try args.requiredString("id")
        guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ToolFailure(ToolErrorCode.badArguments, "'id' must be a checkpoint identifier.")
        }
        guard TaskCheckpointStore.shared.isEnabled,
              let checkpoint = TaskCheckpointStore.shared.find(id: id) else {
            return ToolResults.success([
                "found": false,
                "id": id.uuidString,
                "text": "No saved checkpoint with that identifier.",
            ])
        }
        return ToolResults.success(CheckpointTools.detail(checkpoint))
    }

    // MARK: MCP

    /// Lists configured MCP servers without launching any of them. Only the
    /// command's file name, argument count and environment variable keys are
    /// exposed — never argument text or environment values.
    public nonisolated static func mcpServers(_ args: ToolArguments) async -> ToolResult {
        let configuration: MCPConfiguration
        do {
            configuration = try MCPConfiguration.load()
        } catch {
            return ToolResults.failure(
                ToolErrorCode.mcpFailed,
                "The MCP configuration could not be read."
            )
        }
        let statuses = await MainActor.run { MCPStatusRegistry.shared.all() }
        let summaries = MCPDiscovery.summaries(configuration: configuration, statuses: statuses)
        return ToolResults.success([
            "text": MCPDiscovery.serversText(summaries),
            "servers": MCPDiscovery.rows(summaries),
        ])
    }

    /// Launches one configured server long enough to list its tools, capped at
    /// 50 entries, then disconnects. Read-only and allowed by the gate.
    public nonisolated static func mcpListTools(_ args: ToolArguments) async -> ToolResult {
        let serverName: String
        do {
            serverName = try args.requiredString("server")
        } catch let failure as ToolFailure {
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            return ToolResults.failure(ToolErrorCode.badArguments, "Missing or invalid 'server'.")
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
        guard !server.disabled else {
            return ToolResults.failure(ToolErrorCode.mcpFailed, "That MCP server is disabled.")
        }
        do {
            let tools = try await MCPDiscovery.listTools(server: server)
            return ToolResults.success([
                "server": server.name,
                "tools": MCPDiscovery.toolRows(tools),
                "text": MCPDiscovery.toolsText(serverName: server.name, tools: tools),
            ])
        } catch let error as MCPDiscoveryError {
            let failure = Self.mcpDiscoveryFailure(error)
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            let failure = MCPErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        }
    }

    /// Runs off the main actor so reading the config and waiting on the
    /// server never blocks the UI. Validates the tool exists and the
    /// arguments match its advertised schema before calling it.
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
        guard !server.disabled else {
            return ToolResults.failure(ToolErrorCode.mcpFailed, "That MCP server is disabled.")
        }

        do {
            let result = try await MCPDiscovery.callTool(
                server: server,
                tool: toolName,
                arguments: callArguments
            )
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
        } catch let error as MCPDiscoveryError {
            let failure = Self.mcpDiscoveryFailure(error)
            return ToolResults.failure(failure.code, failure.message)
        } catch {
            let failure = MCPErrorMapping.failure(for: error)
            return ToolResults.failure(failure.code, failure.message)
        }
    }

    public nonisolated static func mcpDiscoveryFailure(_ error: MCPDiscoveryError) -> ToolFailure {
        switch error {
        case .serverNotConfigured:
            return ToolFailure(ToolErrorCode.mcpServerNotConfigured, "That MCP server is not configured.")
        case .serverDisabled:
            return ToolFailure(ToolErrorCode.mcpFailed, "That MCP server is disabled.")
        case .toolNotConfigured:
            return ToolFailure(ToolErrorCode.mcpFailed, "That tool is not offered by the MCP server.")
        case .invalidArguments:
            return ToolFailure(ToolErrorCode.badArguments, "The arguments do not match the tool schema.")
        }
    }
}
