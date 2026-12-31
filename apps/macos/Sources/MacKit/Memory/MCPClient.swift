import CoreFoundation
import Darwin
import Foundation

// MARK: - JSON value

/// A parsed JSON value. Used for JSON-RPC payloads and MCP tool schemas so
/// the parsing helpers stay `Equatable` and `Sendable`.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(any: Any) {
        switch any {
        case is NSNull:
            self = .null
        case let string as String:
            self = .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        case let array as [Any]:
            self = .array(array.map { JSONValue(any: $0) })
        case let object as [String: Any]:
            self = .object(object.mapValues { JSONValue(any: $0) })
        default:
            self = .null
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        guard case .number(let value) = self else { return nil }
        guard value.isFinite, value == value.rounded(),
              value >= -9_007_199_254_740_992, value <= 9_007_199_254_740_992 else {
            return nil
        }
        return Int(value)
    }

    /// Converts back to JSON-serialisable Foundation objects.
    public func toAny() -> Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .number(let value):
            if value.isFinite, value == value.rounded(),
               value >= -9_007_199_254_740_992, value <= 9_007_199_254_740_992 {
                return Int(value)
            }
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.map { $0.toAny() }
        case .object(let object):
            return object.mapValues { $0.toAny() }
        }
    }
}

// MARK: - Model Context Protocol types

/// One tool advertised by an MCP server.
///
/// `@unchecked Sendable` is safe in practice because `inputSchema` only
/// holds JSON values and is treated as immutable after creation.
public struct MCPTool: Equatable, @unchecked Sendable {
    public var name: String
    public var description: String
    public var inputSchema: [String: Any]

    public init(name: String, description: String = "", inputSchema: [String: Any] = [:]) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public static func == (lhs: MCPTool, rhs: MCPTool) -> Bool {
        guard lhs.name == rhs.name, lhs.description == rhs.description else {
            return false
        }
        return JSONValue(any: lhs.inputSchema) == JSONValue(any: rhs.inputSchema)
    }
}

public enum MCPError: Error, Equatable, Sendable {
    case notStarted
    case processFailed
    case timeout
    case badResponse
    case rpcError(Int, String)
}

// MARK: - JSON-RPC framing

public enum JSONRPCResponse: Equatable, Sendable {
    case result(id: Int, value: JSONValue)
    case error(id: Int?, code: Int, message: String)
    case notification(method: String, params: JSONValue)
    case invalid
}

/// Pure JSON-RPC 2.0 line framing for the MCP stdio transport. Requests and
/// notifications encode to a single line (no trailing newline; the client
/// appends `\n` when writing).
public enum JSONRPC {
    public static let version = "2.0"

    public static func request(id: Int, method: String, params: [String: Any]?) -> Data {
        var object: [String: Any] = ["jsonrpc": version, "id": id, "method": method]
        if let params {
            object["params"] = params
        }
        return encode(object)
    }

    public static func notification(method: String, params: [String: Any]? = nil) -> Data {
        var object: [String: Any] = ["jsonrpc": version, "method": method]
        if let params {
            object["params"] = params
        }
        return encode(object)
    }

    public static func parseResponse(_ line: Data) -> JSONRPCResponse {
        let bytes = line.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
        guard !bytes.isEmpty else { return .invalid }
        guard let raw = try? JSONSerialization.jsonObject(with: Data(bytes), options: []),
              let object = raw as? [String: Any] else {
            return .invalid
        }
        guard (object["jsonrpc"] as? String) == version else { return .invalid }

        if let method = object["method"] as? String {
            // Server-initiated notifications have no id. Server-initiated
            // requests are not part of this minimal client.
            if object["id"] != nil, !(object["id"] is NSNull) {
                return .invalid
            }
            let params = JSONValue(any: object).objectValue?["params"] ?? .null
            return .notification(method: method, params: params)
        }

        if let rawError = object["error"] {
            guard let errorObject = rawError as? [String: Any] else { return .invalid }
            let code = (errorObject["code"] as? NSNumber)?.intValue ?? 0
            let message = errorObject["message"] as? String ?? ""
            return .error(id: intID(object["id"]), code: code, message: message)
        }

        guard let rawResult = object["result"], let id = intID(object["id"]) else {
            return .invalid
        }
        return .result(id: id, value: JSONValue(any: rawResult))
    }

    static func intID(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if value is NSNull { return nil }
        if let string = value as? String { return Int(string) }
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(),
              double >= -9_007_199_254_740_992, double <= 9_007_199_254_740_992 else {
            return nil
        }
        return Int(double)
    }

    private static func encode(_ object: [String: Any]) -> Data {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            return data
        }
        // All callers pass JSON values; this fallback only keeps the helper
        // total for unexpected input.
        let fallback: [String: Any] = ["jsonrpc": version]
        return (try? JSONSerialization.data(withJSONObject: fallback, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

// MARK: - MCP stdio client

/// Minimal MCP client speaking newline-delimited JSON-RPC 2.0 over a child
/// process's stdin and stdout.
///
/// The client only launches a server the caller explicitly configured; it
/// never discovers or auto-runs servers. Server stderr is drained and
/// counted, never logged or kept. This is an internal transport for the
/// future tools layer: callers remain responsible for routing tool calls
/// through the safety gate.
public actor MCPClient {
    public static let protocolVersion = "2024-11-05"
    public static let clientName = "Mac"
    public static let clientVersion = "0.1.0"
    public static let defaultTimeout: TimeInterval = 10
    static let maxLineBytes = 4 * 1024 * 1024
    static let maxToolPages = 50

    private enum State {
        case idle
        case starting
        case running
        case stopped
        case failed
    }

    private struct Pending {
        let continuation: CheckedContinuation<JSONValue, Error>
        let timeoutTask: Task<Void, Never>
    }

    private let command: String
    private let arguments: [String]
    private let environment: [String: String]
    private let timeoutSeconds: TimeInterval

    private var state: State = .idle
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var pending: [Int: Pending] = [:]
    private var nextID = 0
    private var generation = 0
    private var stderrBytes = 0

    public init(
        command: String,
        arguments: [String],
        environment: [String: String] = [:],
        timeoutSeconds: TimeInterval = MCPClient.defaultTimeout
    ) {
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.timeoutSeconds = max(0.1, timeoutSeconds)
    }

    public var isRunning: Bool {
        state == .running
    }

    /// Bytes drained from the server's stderr. Only the count is kept.
    public var stderrByteCount: Int {
        stderrBytes
    }

    // MARK: Lifecycle

    /// Launches the configured server and runs the MCP initialization
    /// handshake. Calling `start` while already running is a no-op.
    public func start() async throws {
        try Task.checkCancellation()
        switch state {
        case .running, .starting:
            return
        case .idle, .stopped, .failed:
            break
        }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPError.processFailed
        }

        shutdown(failPendingWith: .processFailed)
        let launchGeneration = generation
        state = .starting
        nextID = 0
        stderrBytes = 0

        let process = Process()
        if command.contains("/") {
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = arguments
        } else {
            // The system's env tool resolves bare commands using the child's PATH.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["--", command] + arguments
        }
        // Keep command lookup, the home directory and temporary files working
        // without forwarding ambient credentials or runtime configuration.
        let platformVariables: Set<String> = ["PATH", "HOME", "TMPDIR"]
        let platformEnvironment = ProcessInfo.processInfo.environment.filter { platformVariables.contains($0.key) }
        process.environment = platformEnvironment.merging(environment) { _, configured in configured }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let lineBuffer = LineBuffer(maxLineBytes: Self.maxLineBytes)
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines = lineBuffer.append(data)
            guard !lines.isEmpty else { return }
            Task { [weak self] in
                for line in lines {
                    await self?.receive(line: line, generation: launchGeneration)
                }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let count = data.count
            Task { [weak self] in
                await self?.noteStderr(count: count, generation: launchGeneration)
            }
        }
        process.terminationHandler = { [weak self] _ in
            Task { [weak self] in
                await self?.processEnded(generation: launchGeneration)
            }
        }

        do {
            // A server can close stdin at any time. Report EPIPE instead of
            // letting the write terminate the app with SIGPIPE.
            guard fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw MCPError.processFailed
            }
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            closeActiveHandles(stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
            state = .idle
            throw MCPError.processFailed
        }

        self.process = process
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe

        do {
            let initializeParams: [String: Any] = [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": Self.clientName,
                    "version": Self.clientVersion,
                ],
            ]
            _ = try await sendRequest(method: "initialize", params: initializeParams)
            guard launchGeneration == generation, state == .starting else {
                throw MCPError.processFailed
            }
            try sendNotification(method: "notifications/initialized", params: nil)
            state = .running
        } catch {
            if launchGeneration == generation {
                shutdown(failPendingWith: .processFailed)
            }
            throw error
        }
    }

    /// Terminates the server, closes pipes and fails any pending requests.
    public func stop() {
        shutdown(failPendingWith: .processFailed)
    }

    // MARK: Tools

    public func listTools() async throws -> [MCPTool] {
        try requireRunning()
        var tools: [MCPTool] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<Self.maxToolPages {
            var params: [String: Any] = [:]
            if let cursor {
                params["cursor"] = cursor
            }
            let value = try await sendRequest(method: "tools/list", params: params)
            guard case .object(let object) = value, let rawTools = object["tools"]?.arrayValue else {
                throw MCPError.badResponse
            }
            for raw in rawTools {
                guard case .object(let tool) = raw,
                      let name = tool["name"]?.stringValue, !name.isEmpty else {
                    continue
                }
                let description = tool["description"]?.stringValue ?? ""
                var schema: [String: Any] = [:]
                if case .object(let schemaObject)? = tool["inputSchema"] {
                    schema = schemaObject.mapValues { $0.toAny() }
                }
                tools.append(MCPTool(name: name, description: description, inputSchema: schema))
            }
            if let next = object["nextCursor"]?.stringValue, !next.isEmpty, seen.insert(next).inserted {
                cursor = next
            } else {
                break
            }
        }
        return tools
    }

    /// Calls one server tool. Text content blocks are joined with newlines
    /// into `output["text"]`; `isError: true` returns `ok: false`.
    public func callTool(name: String, arguments: [String: Any] = [:]) async throws -> ToolResult {
        try requireRunning()
        guard !name.isEmpty else { throw MCPError.badResponse }
        let params: [String: Any] = ["name": name, "arguments": arguments]
        let value = try await sendRequest(method: "tools/call", params: params)
        guard case .object(let object) = value else {
            throw MCPError.badResponse
        }
        var texts: [String] = []
        if let content = object["content"], content != .null {
            guard let blocks = content.arrayValue else {
                throw MCPError.badResponse
            }
            for block in blocks {
                guard case .object(let item) = block else { continue }
                if item["type"]?.stringValue == "text", let text = item["text"]?.stringValue {
                    texts.append(text)
                }
            }
        }
        let isError = object["isError"]?.boolValue ?? false
        return ToolResult(
            ok: !isError,
            output: ["text": texts.joined(separator: "\n")],
            error: isError ? "mcp_tool_error" : nil
        )
    }

    // MARK: Requests

    private func requireRunning() throws {
        switch state {
        case .running:
            return
        case .failed:
            throw MCPError.processFailed
        case .idle, .starting, .stopped:
            throw MCPError.notStarted
        }
    }

    private func sendRequest(method: String, params: [String: Any]?) async throws -> JSONValue {
        try Task.checkCancellation()
        switch state {
        case .running, .starting:
            break
        case .failed:
            throw MCPError.processFailed
        case .idle, .stopped:
            throw MCPError.notStarted
        }
        guard let stdinPipe else { throw MCPError.notStarted }
        guard JSONSerialization.isValidJSONObject(params ?? [:]) else {
            throw MCPError.badResponse
        }

        nextID += 1
        let id = nextID
        let requestGeneration = generation
        let data = JSONRPC.request(id: id, method: method, params: params)
        do {
            try writeLine(data, to: stdinPipe)
        } catch {
            throw MCPError.processFailed
        }

        let timeoutSeconds = self.timeoutSeconds
        let timeoutTask = Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            await self?.timeoutRequest(id: id, generation: requestGeneration)
        }

        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                pending[id] = Pending(continuation: continuation, timeoutTask: timeoutTask)
            }
        } onCancel: { [weak self] in
            Task { [weak self] in
                await self?.cancelRequest(id: id, generation: requestGeneration)
            }
        }
        try Task.checkCancellation()
        return value
    }

    private func sendNotification(method: String, params: [String: Any]?) throws {
        guard let stdinPipe else { throw MCPError.notStarted }
        let data = JSONRPC.notification(method: method, params: params)
        do {
            try writeLine(data, to: stdinPipe)
        } catch {
            throw MCPError.processFailed
        }
    }

    private func writeLine(_ data: Data, to pipe: Pipe) throws {
        var line = data
        line.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: line)
    }

    private func receive(line: Data, generation: Int) {
        guard generation == self.generation else { return }
        switch JSONRPC.parseResponse(line) {
        case .result(let id, let value):
            complete(id: id, with: .success(value))
        case .error(let id, let code, let message):
            guard let id else { return }
            complete(id: id, with: .failure(MCPError.rpcError(code, message)))
        case .notification, .invalid:
            return
        }
    }

    private func complete(id: Int, with result: Swift.Result<JSONValue, MCPError>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timeoutTask.cancel()
        entry.continuation.resume(with: result)
    }

    private func timeoutRequest(id: Int, generation: Int) {
        guard generation == self.generation else { return }
        complete(id: id, with: .failure(.timeout))
    }

    private func cancelRequest(id: Int, generation: Int) {
        guard generation == self.generation, let entry = pending.removeValue(forKey: id) else { return }
        entry.timeoutTask.cancel()
        entry.continuation.resume(throwing: CancellationError())
    }

    // MARK: Process events

    private func noteStderr(count: Int, generation: Int) {
        guard generation == self.generation else { return }
        stderrBytes += count
    }

    private func processEnded(generation: Int) {
        guard generation == self.generation else { return }
        switch state {
        case .idle, .stopped:
            return
        case .starting, .running, .failed:
            break
        }
        state = .failed
        failAllPending(with: .processFailed)
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        closeActiveHandles(stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
        process?.terminationHandler = nil
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
    }

    private func shutdown(failPendingWith error: MCPError) {
        generation += 1
        state = .stopped
        failAllPending(with: error)
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        closeActiveHandles(stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
    }

    private func failAllPending(with error: MCPError) {
        let entries = pending
        pending.removeAll()
        for (_, entry) in entries {
            entry.timeoutTask.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    private func closeActiveHandles(stdin: Pipe?, stdout: Pipe?, stderr: Pipe?) {
        try? stdin?.fileHandleForWriting.close()
        try? stdout?.fileHandleForReading.close()
        try? stderr?.fileHandleForReading.close()
    }

    deinit {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        if let process, process.isRunning {
            process.terminate()
        }
        try? stdinPipe?.fileHandleForWriting.close()
        try? stdoutPipe?.fileHandleForReading.close()
        try? stderrPipe?.fileHandleForReading.close()
    }
}

// MARK: - Line buffer

/// Splits stdout chunks into newline-terminated lines and bounds the
/// amount of memory an oversized line can hold. Thread-safe because the
/// pipe readability handler runs off the actor.
final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxLineBytes: Int
    private var buffer: [UInt8] = []
    private var discardingOversizedLine = false

    init(maxLineBytes: Int) {
        self.maxLineBytes = max(1, maxLineBytes)
    }

    func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var lines: [Data] = []
        for byte in chunk {
            if byte == 0x0A {
                if discardingOversizedLine {
                    discardingOversizedLine = false
                    buffer.removeAll(keepingCapacity: true)
                    continue
                }
                if buffer.last == 0x0D {
                    buffer.removeLast()
                }
                if !buffer.isEmpty {
                    lines.append(Data(buffer))
                }
                buffer.removeAll(keepingCapacity: true)
            } else if !discardingOversizedLine {
                buffer.append(byte)
                if buffer.count > maxLineBytes {
                    discardingOversizedLine = true
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        }
        return lines
    }
}
