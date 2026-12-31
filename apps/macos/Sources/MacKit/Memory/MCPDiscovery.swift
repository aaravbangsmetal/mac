import CoreFoundation
import Foundation
import Observation

// MARK: - Connection status

/// Outcome of the most recent MCP call or tool listing. MCP servers run only
/// for the duration of one request, so a server is always disconnected when
/// idle; this records how the last launch ended.
public enum MCPLastCall: String, Equatable, Sendable {
    case never
    case ok
    case failed
    case timeout
    case cancelled
}

public struct MCPServerRecordStatus: Equatable, Sendable {
    public var lastCall: MCPLastCall
    public var lastUsedAt: Date?
    public var toolCount: Int?

    public init(lastCall: MCPLastCall = .never, lastUsedAt: Date? = nil, toolCount: Int? = nil) {
        self.lastCall = lastCall
        self.lastUsedAt = lastUsedAt
        self.toolCount = toolCount
    }
}

/// In-memory outcome per configured server. Nothing here is persisted and no
/// server content or environment values are kept.
@MainActor
@Observable
public final class MCPStatusRegistry {
    public static let shared = MCPStatusRegistry()

    private var records: [String: MCPServerRecordStatus] = [:]

    public init() {}

    public func status(for name: String) -> MCPServerRecordStatus {
        records[name] ?? MCPServerRecordStatus()
    }

    public func all() -> [String: MCPServerRecordStatus] {
        records
    }

    public func record(name: String, outcome: MCPLastCall, toolCount: Int? = nil, at: Date = Date()) {
        var existing = records[name] ?? MCPServerRecordStatus()
        existing.lastCall = outcome
        existing.lastUsedAt = at
        if let toolCount {
            existing.toolCount = toolCount
        }
        records[name] = existing
    }

    public func reset(name: String) {
        records.removeValue(forKey: name)
    }

    public func clear() {
        records.removeAll()
    }
}

// MARK: - Argument schema validation

public enum MCPArgumentError: Error, Equatable, Sendable {
    case wrongType(String, expected: String)
    case missingRequired(String)
    case notInEnum(String)
    case unexpectedArgument(String)
}

/// Minimal JSON Schema check for MCP tool arguments. It covers object type,
/// required keys, property types, enums, array items and
/// `additionalProperties: false`. Unknown keywords are ignored.
public enum MCPArgumentValidator {
    public static func validate(arguments: [String: Any], schema: [String: Any]) -> MCPArgumentError? {
        let schemaValue = JSONValue(any: schema)
        guard case .object(let schemaObject) = schemaValue else { return nil }
        let value = JSONValue(any: arguments)
        return validateValue(value, schema: schemaObject, path: "")
    }

    private static func validateValue(
        _ value: JSONValue,
        schema: [String: JSONValue],
        path: String
    ) -> MCPArgumentError? {
        if let type = schema["type"]?.stringValue {
            switch type {
            case "object":
                guard case .object(let object) = value else {
                    return .wrongType(path, expected: "object")
                }
                return validateObject(object, schema: schema, path: path)
            case "array":
                guard case .array(let items) = value else {
                    return .wrongType(path, expected: "array")
                }
                if case .object(let itemSchema)? = schema["items"] {
                    for item in items {
                        let itemPath = path.isEmpty ? "[]" : "\(path)[]"
                        if let error = validateValue(item, schema: itemSchema, path: itemPath) {
                            return error
                        }
                    }
                }
            case "string":
                guard case .string = value else { return .wrongType(path, expected: "string") }
            case "boolean":
                guard case .bool = value else { return .wrongType(path, expected: "boolean") }
            case "number":
                guard case .number(let number) = value, number.isFinite else {
                    return .wrongType(path, expected: "number")
                }
            case "integer":
                guard case .number(let number) = value, number.isFinite, number == number.rounded() else {
                    return .wrongType(path, expected: "integer")
                }
            case "null":
                guard case .null = value else { return .wrongType(path, expected: "null") }
            default:
                break
            }
        }
        if let allowed = schema["enum"]?.arrayValue, !allowed.contains(value) {
            return .notInEnum(path)
        }
        return nil
    }

    private static func validateObject(
        _ object: [String: JSONValue],
        schema: [String: JSONValue],
        path: String
    ) -> MCPArgumentError? {
        let properties = schema["properties"]?.objectValue ?? [:]
        let prefix = path.isEmpty ? "" : path + "."
        if let required = schema["required"]?.arrayValue {
            for item in required {
                guard let key = item.stringValue else { continue }
                guard let value = object[key], value != .null else {
                    return .missingRequired(prefix + key)
                }
            }
        }
        if schema["additionalProperties"]?.boolValue == false {
            for key in object.keys.sorted() where properties[key] == nil {
                return .unexpectedArgument(prefix + key)
            }
        }
        for key in properties.keys.sorted() {
            guard let value = object[key] else { continue }
            guard case .object(let propertySchema)? = properties[key] else { continue }
            if let error = validateValue(value, schema: propertySchema, path: prefix + key) {
                return error
            }
        }
        return nil
    }
}

// MARK: - Discovery

public enum MCPDiscoveryError: Error, Equatable, Sendable {
    case serverNotConfigured
    case serverDisabled
    case toolNotConfigured
    case invalidArguments(MCPArgumentError)
}

/// Safe summary of one configured server. It exposes only the command's file
/// name, the argument count and environment variable names — never argument
/// text or environment values.
public struct MCPServerSummary: Equatable, Sendable {
    public let name: String
    public let commandName: String
    public let argumentCount: Int
    public let environmentKeys: [String]
    public let disabled: Bool
    public let timeoutMs: Int
    public let timeoutSeconds: TimeInterval
    public let status: MCPServerRecordStatus

    public init(name: String, commandName: String, argumentCount: Int, environmentKeys: [String], disabled: Bool, timeoutMs: Int, timeoutSeconds: TimeInterval, status: MCPServerRecordStatus) {
        self.name = name
        self.commandName = commandName
        self.argumentCount = argumentCount
        self.environmentKeys = environmentKeys
        self.disabled = disabled
        self.timeoutMs = timeoutMs
        self.timeoutSeconds = timeoutSeconds
        self.status = status
    }

    public init(server: MCPServerConfig, status: MCPServerRecordStatus) {
        self.init(
            name: server.name,
            commandName: server.commandName,
            argumentCount: server.arguments.count,
            environmentKeys: server.environmentKeys,
            disabled: server.disabled,
            timeoutMs: server.effectiveTimeoutMs,
            timeoutSeconds: server.timeoutSeconds,
            status: status
        )
    }
}

public enum MCPDiscovery {
    public static let maxListedTools = 50
    public static let maxDescriptionLength = 300
    public static let maxSchemaBytes = 4_000
    public static let textLimit = 16_000

    // MARK: Server summaries (never launches)

    public static func summaries(
        configuration: MCPConfiguration,
        statuses: [String: MCPServerRecordStatus] = [:]
    ) -> [MCPServerSummary] {
        configuration.servers.values
            .sorted { $0.name < $1.name }
            .map { server in
                MCPServerSummary(server: server, status: statuses[server.name] ?? MCPServerRecordStatus())
            }
    }

    public static func rows(_ summaries: [MCPServerSummary]) -> [[String: Any]] {
        summaries.map { summary in
            var row: [String: Any] = [
                "name": summary.name,
                "command": summary.commandName,
                "arg_count": summary.argumentCount,
                "env_keys": summary.environmentKeys,
                "disabled": summary.disabled,
                "timeout_ms": summary.timeoutMs,
                "connected": false,
                "disconnected": true,
                "last_call": summary.status.lastCall.rawValue,
            ]
            if let used = summary.status.lastUsedAt {
                row["last_used_at"] = NotesTools.iso(used)
            }
            if let count = summary.status.toolCount {
                row["tool_count"] = count
            }
            return row
        }
    }

    public static func serversText(_ summaries: [MCPServerSummary]) -> String {
        guard !summaries.isEmpty else {
            return "No MCP servers are configured."
        }
        var lines = ["MCP servers (each call starts the server and disconnects afterwards):"]
        for summary in summaries {
            var parts: [String] = []
            if summary.disabled { parts.append("disabled") }
            parts.append("timeout \(summary.timeoutMs) ms")
            if !summary.environmentKeys.isEmpty {
                parts.append("env keys: \(summary.environmentKeys.joined(separator: ", "))")
            }
            parts.append("last call: \(summary.status.lastCall.rawValue)")
            if let count = summary.status.toolCount {
                parts.append("\(count) tools")
            }
            lines.append("- \(summary.name): \(summary.commandName) (\(parts.joined(separator: ", ")))")
        }
        return OutputCapper.cap(lines.joined(separator: "\n"), limit: textLimit)
    }

    // MARK: Tool listing and calls

    public static func listTools(server: MCPServerConfig) async throws -> [MCPTool] {
        guard !server.disabled else { throw MCPDiscoveryError.serverDisabled }
        let client = makeClient(for: server)
        do {
            try await client.start()
            let tools = Array(try await client.listTools().prefix(maxListedTools))
            await client.stop()
            await record(server.name, outcome: .ok, toolCount: tools.count)
            return tools
        } catch {
            await client.stop()
            await record(server.name, outcome: Self.outcome(for: error), toolCount: nil)
            throw error
        }
    }

    public static func listTools(serverName: String, configuration: MCPConfiguration) async throws -> [MCPTool] {
        guard let server = configuration.server(named: serverName) else {
            throw MCPDiscoveryError.serverNotConfigured
        }
        return try await listTools(server: server)
    }

    /// Launches the server, verifies the tool exists and that the arguments
    /// match its advertised schema, calls it, then always disconnects.
    public static func callTool(
        server: MCPServerConfig,
        tool toolName: String,
        arguments: sending [String: Any]
    ) async throws -> ToolResult {
        guard !server.disabled else { throw MCPDiscoveryError.serverDisabled }
        guard !toolName.isEmpty else { throw MCPDiscoveryError.toolNotConfigured }
        let client = makeClient(for: server)
        var listedCount: Int?
        do {
            try await client.start()
            let tools = try await client.listTools()
            listedCount = min(tools.count, maxListedTools)
            guard let tool = tools.first(where: { $0.name == toolName }) else {
                throw MCPDiscoveryError.toolNotConfigured
            }
            if let issue = MCPArgumentValidator.validate(arguments: arguments, schema: tool.inputSchema) {
                throw MCPDiscoveryError.invalidArguments(issue)
            }
            var callArguments: [String: Any] = [:]
            for (key, value) in arguments {
                callArguments[key] = value
            }
            let result = try await client.callTool(name: toolName, arguments: callArguments)
            await client.stop()
            await record(server.name, outcome: result.ok ? .ok : .failed, toolCount: listedCount)
            return result
        } catch {
            await client.stop()
            let outcome: MCPLastCall
            if error is MCPDiscoveryError {
                outcome = .failed
            } else {
                outcome = Self.outcome(for: error)
            }
            await record(server.name, outcome: outcome, toolCount: listedCount)
            throw error
        }
    }

    public static func toolRows(_ tools: [MCPTool]) -> [[String: Any]] {
        tools.prefix(maxListedTools).map { tool in
            [
                "name": tool.name,
                "description": clean(tool.description, limit: maxDescriptionLength),
                "input_schema": boundedSchema(tool.inputSchema),
            ]
        }
    }

    public static func toolsText(serverName: String, tools: [MCPTool]) -> String {
        let listed = Array(tools.prefix(maxListedTools))
        guard !listed.isEmpty else {
            return "MCP server \(serverName) offers no tools."
        }
        var lines = ["MCP server \(serverName) offers \(listed.count) tools:"]
        for tool in listed {
            let description = clean(tool.description, limit: maxDescriptionLength)
            lines.append(description.isEmpty ? "- \(tool.name)" : "- \(tool.name): \(description)")
        }
        return OutputCapper.cap(lines.joined(separator: "\n"), limit: textLimit)
    }

    public static func outcome(for error: Error) -> MCPLastCall {
        if let mcp = error as? MCPError, mcp == .timeout {
            return .timeout
        }
        if error is CancellationError {
            return .cancelled
        }
        return .failed
    }

    // MARK: Helpers

    static func makeClient(for server: MCPServerConfig) -> MCPClient {
        MCPClient(
            command: server.command,
            arguments: server.arguments,
            environment: server.environment,
            timeoutSeconds: server.timeoutSeconds
        )
    }

    static func clean(_ raw: String, limit: Int) -> String {
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard limit > 0, collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit))
    }

    static func boundedSchema(_ schema: [String: Any]) -> [String: Any] {
        guard JSONSerialization.isValidJSONObject(schema),
              let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
              data.count <= maxSchemaBytes else {
            return ["type": "object"]
        }
        return schema
    }

    static func record(_ name: String, outcome: MCPLastCall, toolCount: Int?) async {
        await MainActor.run {
            MCPStatusRegistry.shared.record(name: name, outcome: outcome, toolCount: toolCount)
        }
    }
}
