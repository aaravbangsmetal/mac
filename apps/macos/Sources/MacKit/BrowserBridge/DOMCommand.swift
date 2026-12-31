import Foundation

/// A JSON value decoded without Objective-C bridging, so booleans, numbers
/// and nulls stay distinct and the type is `Equatable` and `Sendable`.
public enum DOMJSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([DOMJSONValue])
    case object([String: DOMJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([DOMJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: DOMJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self {
            return value
        }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self {
            return value
        }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let value) = self {
            return value
        }
        return nil
    }

    public var intValue: Int? {
        if case .number(let value) = self {
            return Int(exactly: value)
        }
        return nil
    }

    public var objectValue: [String: DOMJSONValue]? {
        if case .object(let value) = self {
            return value
        }
        return nil
    }

    public var arrayValue: [DOMJSONValue]? {
        if case .array(let value) = self {
            return value
        }
        return nil
    }

    public subscript(key: String) -> DOMJSONValue? {
        objectValue?[key]
    }

    /// A Foundation object suitable for `JSONSerialization`.
    public var anyValue: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .number(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.map { $0.anyValue }
        case .object(let fields):
            var result: [String: Any] = [:]
            for (key, value) in fields {
                result[key] = value.anyValue
            }
            return result
        }
    }
}

/// Opaque identity of a page observation: which tab, which document load and
/// which snapshot within that document. Refs are only valid for one snapshot.
public struct BrowserIdentity: Equatable, Hashable, Sendable {
    public var tabId: Int
    public var documentId: String
    public var snapshotId: Int

    public init(tabId: Int, documentId: String, snapshotId: Int) {
        self.tabId = tabId
        self.documentId = documentId
        self.snapshotId = snapshotId
    }
}

/// The identity an action is planned against, plus the element ref when the
/// action targets a specific control. Sent as `params.expected`.
public struct BrowserExpected: Equatable, Sendable {
    public var identity: BrowserIdentity
    public var ref: Int?

    public init(identity: BrowserIdentity, ref: Int? = nil) {
        self.identity = identity
        self.ref = ref
    }

    public init(tabId: Int, documentId: String, snapshotId: Int, ref: Int? = nil) {
        self.identity = BrowserIdentity(tabId: tabId, documentId: documentId, snapshotId: snapshotId)
        self.ref = ref
    }

    public var jsonObject: [String: Any] {
        var result: [String: Any] = [
            "tabId": identity.tabId,
            "documentId": identity.documentId,
            "snapshotId": identity.snapshotId,
        ]
        if let ref {
            result["ref"] = ref
        }
        return result
    }

    public static func parse(_ value: DOMJSONValue?, allowsRef: Bool) -> BrowserExpected? {
        guard let object = value?.objectValue else {
            return nil
        }
        guard let tabId = object["tabId"]?.intValue,
              let documentId = object["documentId"]?.stringValue,
              !documentId.isEmpty,
              let snapshotId = object["snapshotId"]?.intValue,
              snapshotId >= 0 else {
            return nil
        }
        var ref: Int?
        if let rawRef = object["ref"], rawRef != .null {
            guard allowsRef, let parsed = rawRef.intValue, parsed >= 1 else {
                return nil
            }
            ref = parsed
        }
        return BrowserExpected(
            identity: BrowserIdentity(tabId: tabId, documentId: documentId, snapshotId: snapshotId),
            ref: ref
        )
    }
}

/// Parameters for `browser_wait`: observe text, URL or stability in the bound
/// document. The extension returns one of satisfied, timed_out, page_changed or
/// cancelled with a waited time in milliseconds.
public struct BrowserWaitRequest: Equatable, Sendable {
    public var expected: BrowserIdentity?
    public var timeoutMs: Int?
    public var expectText: String?
    public var goneText: String?
    public var expectURLContains: String?
    public var stableMs: Int?

    public init(
        expected: BrowserIdentity? = nil,
        timeoutMs: Int? = nil,
        expectText: String? = nil,
        goneText: String? = nil,
        expectURLContains: String? = nil,
        stableMs: Int? = nil
    ) {
        self.expected = expected
        self.timeoutMs = timeoutMs
        self.expectText = expectText
        self.goneText = goneText
        self.expectURLContains = expectURLContains
        self.stableMs = stableMs
    }

    /// At least one condition or a positive stability window is required.
    public var hasCondition: Bool {
        if let expectText, !expectText.isEmpty { return true }
        if let goneText, !goneText.isEmpty { return true }
        if let expectURLContains, !expectURLContains.isEmpty { return true }
        if let stableMs, stableMs > 0 { return true }
        return false
    }

    public var paramsObject: [String: Any] {
        var params: [String: Any] = [:]
        if let expected {
            params["expected"] = [
                "tabId": expected.tabId,
                "documentId": expected.documentId,
                "snapshotId": expected.snapshotId,
            ]
        }
        if let value = timeoutMs { params["timeout_ms"] = value }
        if let value = expectText { params["expect_text"] = value }
        if let value = goneText { params["gone_text"] = value }
        if let value = expectURLContains { params["expect_url_contains"] = value }
        if let value = stableMs { params["stable_ms"] = value }
        return params
    }

    public static func parse(_ params: [String: DOMJSONValue]) -> BrowserWaitRequest? {
        var expected: BrowserIdentity?
        if let rawExpected = params["expected"], rawExpected != .null {
            guard let object = rawExpected.objectValue,
                  let tabId = object["tabId"]?.intValue,
                  let documentId = object["documentId"]?.stringValue,
                  !documentId.isEmpty,
                  let snapshotId = object["snapshotId"]?.intValue,
                  snapshotId >= 0 else {
                return nil
            }
            expected = BrowserIdentity(tabId: tabId, documentId: documentId, snapshotId: snapshotId)
        }
        func optionalInt(_ key: String) -> Int?? {
            guard let raw = params[key], raw != .null else { return .some(nil) }
            guard let value = raw.intValue, value >= 0 else { return nil }
            return .some(value)
        }
        guard let timeout = optionalInt("timeout_ms"),
              let stable = optionalInt("stable_ms") else {
            return nil
        }
        func optionalString(_ key: String) -> String?? {
            guard let raw = params[key], raw != .null else { return .some(nil) }
            guard let value = raw.stringValue, !value.isEmpty else { return nil }
            return .some(value)
        }
        guard let expectText = optionalString("expect_text"),
              let goneText = optionalString("gone_text"),
              let expectURL = optionalString("expect_url_contains") else {
            return nil
        }
        return BrowserWaitRequest(
            expected: expected,
            timeoutMs: timeout.flatMap { $0 },
            expectText: expectText.flatMap { $0 },
            goneText: goneText.flatMap { $0 },
            expectURLContains: expectURL.flatMap { $0 },
            stableMs: stable.flatMap { $0 }
        )
    }
}

/// A command the app sends through the native host to the browser extension.
public enum DOMCommand: Equatable, Sendable {
    case snapshot
    case status
    case wait(BrowserWaitRequest)
    case click(BrowserExpected)
    case focus(BrowserExpected)
    case type(BrowserExpected, text: String, replace: Bool)
    case select(BrowserExpected, option: String)
    case scroll(expected: BrowserExpected, dx: Double, dy: Double)

    public var method: String {
        switch self {
        case .snapshot: return "snapshot"
        case .status: return "status"
        case .wait: return "wait"
        case .click: return "click"
        case .focus: return "focus"
        case .type: return "type"
        case .select: return "select"
        case .scroll: return "scroll"
        }
    }

    /// True for commands that change page state and therefore require the
    /// full expected tab, document and snapshot identity.
    public var isAction: Bool {
        switch self {
        case .snapshot, .status, .wait:
            return false
        case .click, .focus, .type, .select, .scroll:
            return true
        }
    }

    public var expected: BrowserExpected? {
        switch self {
        case .click(let expected), .focus(let expected):
            return expected
        case .type(let expected, _, _), .select(let expected, _):
            return expected
        case .scroll(let expected, _, _):
            return expected
        case .snapshot, .status, .wait:
            return nil
        }
    }

    public var waitRequest: BrowserWaitRequest? {
        if case .wait(let request) = self {
            return request
        }
        return nil
    }

    /// The JSON request object sent on the native messaging wire.
    public func jsonObject(id: Int) -> [String: Any] {
        var params: [String: Any] = [:]
        switch self {
        case .snapshot, .status:
            break
        case .wait(let request):
            params = request.paramsObject
        case .click(let expected):
            params["expected"] = expected.jsonObject
        case .focus(let expected):
            params["expected"] = expected.jsonObject
        case .type(let expected, let text, let replace):
            params["expected"] = expected.jsonObject
            params["text"] = text
            params["replace"] = replace
        case .select(let expected, let option):
            params["expected"] = expected.jsonObject
            params["option"] = option
        case .scroll(let expected, let dx, let dy):
            params["expected"] = expected.jsonObject
            params["dx"] = dx
            params["dy"] = dy
        }
        return ["id": id, "method": method, "params": params]
    }

    /// Parses a request object, returning `nil` for unknown methods or bad
    /// argument types so the host can answer with `bad_request`.
    public static func parse(message: DOMJSONValue) -> (id: Int, command: DOMCommand)? {
        guard case .object(let fields) = message,
              let id = fields["id"]?.intValue,
              let method = fields["method"]?.stringValue else {
            return nil
        }
        let params: [String: DOMJSONValue]
        if let rawParams = fields["params"], rawParams != .null {
            guard case .object(let object) = rawParams else {
                return nil
            }
            params = object
        } else {
            params = [:]
        }

        let command: DOMCommand
        switch method {
        case "snapshot":
            command = .snapshot
        case "status":
            command = .status
        case "wait":
            guard let request = BrowserWaitRequest.parse(params) else {
                return nil
            }
            command = .wait(request)
        case "click":
            guard let expected = BrowserExpected.parse(params["expected"], allowsRef: true),
                  expected.ref != nil else {
                return nil
            }
            command = .click(expected)
        case "focus":
            guard let expected = BrowserExpected.parse(params["expected"], allowsRef: true),
                  expected.ref != nil else {
                return nil
            }
            command = .focus(expected)
        case "type":
            guard let text = params["text"]?.stringValue,
                  let expected = BrowserExpected.parse(params["expected"], allowsRef: true) else {
                return nil
            }
            var replace = false
            if let rawReplace = params["replace"], rawReplace != .null {
                guard let parsed = rawReplace.boolValue else {
                    return nil
                }
                replace = parsed
            }
            command = .type(expected, text: text, replace: replace)
        case "select":
            guard let expected = BrowserExpected.parse(params["expected"], allowsRef: true),
                  expected.ref != nil,
                  let option = params["option"]?.stringValue else {
                return nil
            }
            command = .select(expected, option: option)
        case "scroll":
            guard let expected = BrowserExpected.parse(params["expected"], allowsRef: false) else {
                return nil
            }
            var dx = 0.0
            if let raw = params["dx"], raw != .null {
                guard let parsed = raw.doubleValue else {
                    return nil
                }
                dx = parsed
            }
            var dy = 0.0
            if let raw = params["dy"], raw != .null {
                guard let parsed = raw.doubleValue else {
                    return nil
                }
                dy = parsed
            }
            command = .scroll(expected: expected, dx: dx, dy: dy)
        default:
            return nil
        }
        return (id: id, command: command)
    }

    public static func parse(data: Data) -> (id: Int, command: DOMCommand)? {
        guard let value = try? JSONDecoder().decode(DOMJSONValue.self, from: data) else {
            return nil
        }
        return parse(message: value)
    }
}

/// Pure identity comparison shared with tests. The extension is authoritative;
/// this catches mismatches before a command is sent and documents the order:
/// tab or document mismatch means the page changed, snapshot mismatch means
/// the reference is stale.
public enum BrowserIdentityCheck: Equatable, Sendable {
    case ok
    case pageChanged
    case staleRef
    case badParams
}

public enum BrowserIdentityValidator {
    public static func validate(
        expected: BrowserExpected,
        current: BrowserIdentity,
        requiresRef: Bool
    ) -> BrowserIdentityCheck {
        if expected.identity.tabId != current.tabId || expected.identity.documentId != current.documentId {
            return .pageChanged
        }
        if expected.identity.snapshotId != current.snapshotId {
            return .staleRef
        }
        if requiresRef {
            guard let ref = expected.ref, ref >= 1 else {
                return .badParams
            }
        } else if let ref = expected.ref, ref < 1 {
            return .badParams
        }
        return .ok
    }
}

/// Observation returned after a browser action. `snapshotId` is already the
/// next snapshot version; old refs must not be reused and the model must take
/// a fresh snapshot before the next action.
public struct BrowserActionObservation: Codable, Equatable, Sendable {
    public var changed: Bool
    public var snapshotId: Int
    public var documentId: String
    public var tabId: Int?
    public var navigated: Bool?
    public var url: String?
    public var title: String?

    public init(
        changed: Bool,
        snapshotId: Int,
        documentId: String,
        tabId: Int? = nil,
        navigated: Bool? = nil,
        url: String? = nil,
        title: String? = nil
    ) {
        self.changed = changed
        self.snapshotId = snapshotId
        self.documentId = documentId
        self.tabId = tabId
        self.navigated = navigated
        self.url = url
        self.title = title
    }
}

/// Result of `browser_wait`. Status is satisfied, timed_out, page_changed or
/// cancelled. Identity fields describe the document observed when the wait
/// ended, if the extension could report them.
public struct BrowserWaitResult: Codable, Equatable, Sendable {
    public var status: String
    public var waitedMs: Int
    public var tabId: Int?
    public var documentId: String?
    public var snapshotId: Int?
    public var url: String?
    public var title: String?

    public init(
        status: String,
        waitedMs: Int,
        tabId: Int? = nil,
        documentId: String? = nil,
        snapshotId: Int? = nil,
        url: String? = nil,
        title: String? = nil
    ) {
        self.status = status
        self.waitedMs = waitedMs
        self.tabId = tabId
        self.documentId = documentId
        self.snapshotId = snapshotId
        self.url = url
        self.title = title
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case waitedMs = "waited_ms"
        case tabId
        case documentId
        case snapshotId
        case url
        case title
    }

    public var isTerminalSuccess: Bool {
        status == "satisfied"
    }
}

/// Result of the extension's `status` method.
public struct BrowserStatusResult: Codable, Equatable, Sendable {
    public var connected: Bool
    public var host: String?
    public var version: String?
    public var hasActiveTab: Bool
    public var activePage: Bool?
    public var documentId: String?
    public var snapshotId: Int?
    public var activeTab: BrowserActiveTab?
    /// Whether the browser reports the active tab's window as focused. Nil on
    /// older extensions that do not send it.
    public var windowFocused: Bool?

    public init(
        connected: Bool,
        host: String? = nil,
        version: String? = nil,
        hasActiveTab: Bool = false,
        activePage: Bool = false,
        documentId: String? = nil,
        snapshotId: Int? = nil,
        activeTab: BrowserActiveTab? = nil,
        windowFocused: Bool? = nil
    ) {
        self.connected = connected
        self.host = host
        self.version = version
        self.hasActiveTab = hasActiveTab
        self.activePage = activePage
        self.documentId = documentId
        self.snapshotId = snapshotId
        self.activeTab = activeTab
        self.windowFocused = windowFocused
    }

    private enum CodingKeys: String, CodingKey {
        case connected
        case host
        case version
        case hasActiveTab
        case activePage
        case documentId
        case snapshotId
        case activeTab
        case windowFocused
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connected = try container.decodeIfPresent(Bool.self, forKey: .connected) ?? false
        host = try container.decodeIfPresent(String.self, forKey: .host)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        hasActiveTab = try container.decodeIfPresent(Bool.self, forKey: .hasActiveTab) ?? false
        activePage = try container.decodeIfPresent(Bool.self, forKey: .activePage)
        documentId = try container.decodeIfPresent(String.self, forKey: .documentId)
        snapshotId = try container.decodeIfPresent(Int.self, forKey: .snapshotId)
        activeTab = try container.decodeIfPresent(BrowserActiveTab.self, forKey: .activeTab)
        windowFocused = try container.decodeIfPresent(Bool.self, forKey: .windowFocused)
    }
}

public struct BrowserActiveTab: Codable, Equatable, Sendable {
    public var tabId: Int
    public var url: String?
    public var title: String?
    public var windowId: Int?

    public init(tabId: Int, url: String? = nil, title: String? = nil, windowId: Int? = nil) {
        self.tabId = tabId
        self.url = url
        self.title = title
        self.windowId = windowId
    }
}

/// App-side connection diagnostics: each condition is reported separately so
/// a missing manifest, a stopped host, a disconnected extension and a page
/// without a content script are never collapsed into one failure.
public struct BrowserConnectionStatus: Equatable, Sendable {
    public var hostRegistered: Bool
    public var hostRunning: Bool
    public var connected: Bool
    public var activePage: Bool
    public var version: String?
    public var error: String?

    public init(
        hostRegistered: Bool,
        hostRunning: Bool,
        connected: Bool,
        activePage: Bool,
        version: String? = nil,
        error: String? = nil
    ) {
        self.hostRegistered = hostRegistered
        self.hostRunning = hostRunning
        self.connected = connected
        self.activePage = activePage
        self.version = version
        self.error = error
    }
}

/// A structured failure from the extension or the transport.
public struct DOMResponseError: Equatable, Sendable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    static func parse(_ value: DOMJSONValue) -> DOMResponseError? {
        switch value {
        case .string(let code):
            return DOMResponseError(code: code, message: code)
        case .object(let fields):
            let code = fields["code"]?.stringValue ?? "request_failed"
            let message = fields["message"]?.stringValue ?? code
            return DOMResponseError(code: code, message: message)
        default:
            return nil
        }
    }
}

/// A response to one `DOMCommand`, as `{id, ok, result?, error?}`.
public struct DOMResponse: Equatable, Sendable {
    public var id: Int
    public var ok: Bool
    public var result: DOMJSONValue?
    public var error: DOMResponseError?

    public init(id: Int, ok: Bool, result: DOMJSONValue? = nil, error: DOMResponseError? = nil) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }

    /// Parses one response line. Never throws: malformed input becomes an
    /// `ok: false` response with code `malformed_response`.
    public static func response(from line: Data) -> DOMResponse {
        do {
            return try parseResponse(from: line)
        } catch {
            return DOMResponse(
                id: 0,
                ok: false,
                result: nil,
                error: DOMResponseError(
                    code: "malformed_response",
                    message: "The response was not a valid bridge message."
                )
            )
        }
    }

    public static func parseResponse(from line: Data) throws -> DOMResponse {
        let value: DOMJSONValue
        do {
            value = try JSONDecoder().decode(DOMJSONValue.self, from: line)
        } catch {
            throw BrowserBridgeError.invalidResponse
        }
        guard case .object(let fields) = value,
              let id = fields["id"]?.intValue,
              let ok = fields["ok"]?.boolValue else {
            throw BrowserBridgeError.invalidResponse
        }
        var result: DOMJSONValue?
        if let raw = fields["result"], raw != .null {
            result = raw
        }
        var error: DOMResponseError?
        if !ok {
            if let raw = fields["error"] {
                error = DOMResponseError.parse(raw)
            }
            if error == nil {
                error = DOMResponseError(code: "request_failed", message: "The request failed.")
            }
        }
        return DOMResponse(id: id, ok: ok, result: result, error: error)
    }

    /// Decodes the `result` payload into a `Decodable` type.
    public func decodeResult<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        guard ok, let result, result != .null else {
            throw BrowserBridgeError.invalidResponse
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(result)
        } catch {
            throw BrowserBridgeError.invalidResponse
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw BrowserBridgeError.decodingFailed
        }
    }

    /// Foundation representation for the native host loop.
    public var dictionary: [String: Any] {
        var output: [String: Any] = ["id": id, "ok": ok]
        if let result {
            output["result"] = result.anyValue
        }
        if let error {
            output["error"] = ["code": error.code, "message": error.message]
        }
        return output
    }
}
