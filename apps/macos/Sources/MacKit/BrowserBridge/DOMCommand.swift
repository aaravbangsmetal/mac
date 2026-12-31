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

/// A command the app sends through the native host to the browser extension.
public enum DOMCommand: Equatable, Sendable {
    case snapshot
    case click(ref: Int)
    case focus(ref: Int)
    case type(ref: Int?, text: String, replace: Bool)
    case select(ref: Int, option: String)
    case scroll(dx: Double, dy: Double)

    public var method: String {
        switch self {
        case .snapshot: return "snapshot"
        case .click: return "click"
        case .focus: return "focus"
        case .type: return "type"
        case .select: return "select"
        case .scroll: return "scroll"
        }
    }

    /// The JSON request object sent on the native messaging wire.
    public func jsonObject(id: Int) -> [String: Any] {
        var params: [String: Any] = [:]
        switch self {
        case .snapshot:
            break
        case .click(let ref):
            params["ref"] = ref
        case .focus(let ref):
            params["ref"] = ref
        case .type(let ref, let text, let replace):
            if let ref {
                params["ref"] = ref
            }
            params["text"] = text
            params["replace"] = replace
        case .select(let ref, let option):
            params["ref"] = ref
            params["option"] = option
        case .scroll(let dx, let dy):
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
        case "click":
            guard let ref = positiveRef(params["ref"]) else {
                return nil
            }
            command = .click(ref: ref)
        case "focus":
            guard let ref = positiveRef(params["ref"]) else {
                return nil
            }
            command = .focus(ref: ref)
        case "type":
            guard let text = params["text"]?.stringValue else {
                return nil
            }
            var ref: Int?
            if let rawRef = params["ref"], rawRef != .null {
                guard let parsed = positiveRef(rawRef) else {
                    return nil
                }
                ref = parsed
            }
            var replace = false
            if let rawReplace = params["replace"], rawReplace != .null {
                guard let parsed = rawReplace.boolValue else {
                    return nil
                }
                replace = parsed
            }
            command = .type(ref: ref, text: text, replace: replace)
        case "select":
            guard let ref = positiveRef(params["ref"]),
                  let option = params["option"]?.stringValue else {
                return nil
            }
            command = .select(ref: ref, option: option)
        case "scroll":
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
            command = .scroll(dx: dx, dy: dy)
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

    private static func positiveRef(_ value: DOMJSONValue?) -> Int? {
        guard let ref = value?.intValue, ref >= 1 else {
            return nil
        }
        return ref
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
