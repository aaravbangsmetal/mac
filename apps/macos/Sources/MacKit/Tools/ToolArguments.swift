import CoreFoundation
import Foundation

/// Stable error codes carried in `tool.result.error`.
public enum ToolErrorCode {
    public static let accessibilityDenied = "accessibility_denied"
    public static let screenRecordingDenied = "screen_recording_denied"
    public static let secureField = "secure_field"
    public static let targetNotFound = "target_not_found"
    public static let targetNotFocused = "target_not_focused"
    public static let badArguments = "bad_arguments"
    public static let unsupported = "unsupported"
    public static let failed = "failed"
    public static let unknownTool = "unknown_tool"
    public static let browserBridgeUnavailable = "browser_bridge_unavailable"
    public static let browserRequestFailed = "browser_request_failed"
    public static let mcpServerNotConfigured = "mcp_server_not_configured"
    public static let mcpFailed = "mcp_failed"
    public static let cancelled = "cancelled"
    public static let targetChanged = "target_changed"
    public static let targetExcluded = "target_excluded"
    public static let needsUserInput = "needs_user_input"
    public static let pathNotAllowed = "path_not_allowed"
    public static let unexpectedEdit = "unexpected_edit"
    public static let binaryFile = "binary_file"
    public static let fileExists = "file_exists"
}

/// A failure that maps directly onto a tool result error code and a short
/// human message. Never carries screen content, typed text or keys.
public struct ToolFailure: Error, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

public enum ToolResults {
    public static func success(
        _ output: [String: Any] = [:],
        effect: EffectEvidence? = nil
    ) -> ToolResult {
        ToolResult(ok: true, output: output, error: nil, effect: effect?.dictionary)
    }

    public static func failure(
        _ code: String,
        _ message: String,
        extra: [String: Any] = [:],
        effect: EffectEvidence? = nil
    ) -> ToolResult {
        var output = extra
        output["message"] = message
        return ToolResult(ok: false, output: output, error: code, effect: effect?.dictionary)
    }
}

/// A tiny Sendable box for values that are only used inside one background
/// closure (for example a CGImage handed to Vision).
public struct UncheckedBox<Value>: @unchecked Sendable {
    public let value: Value

    public init(_ value: Value) {
        self.value = value
    }
}

/// Typed, defensive access to a tool call's JSON arguments. JSON booleans
/// arrive as `NSNumber` too, so booleans and numbers are kept apart.
public struct ToolArguments: @unchecked Sendable {
    public let raw: [String: Any]

    public init(_ raw: [String: Any]) {
        self.raw = raw
    }

    public func has(_ key: String) -> Bool {
        guard let value = raw[key] else { return false }
        return !(value is NSNull)
    }

    public func string(_ key: String) -> String? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        return value as? String
    }

    public func requiredString(_ key: String, allowEmpty: Bool = false) throws -> String {
        guard let value = string(key) else {
            throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid '\(key)'.")
        }
        if !allowEmpty && value.isEmpty {
            throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must not be empty.")
        }
        return value
    }

    /// `nil` when the key is absent; throws when present with a non-string value.
    public func optionalString(_ key: String) throws -> String? {
        guard has(key) else { return nil }
        guard let value = string(key) else {
            throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a string.")
        }
        return value
    }

    public func number(_ key: String) -> Double? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let double = number.doubleValue
            return double.isFinite ? double : nil
        }
        if let double = value as? Double {
            return double.isFinite ? double : nil
        }
        if let integer = value as? Int {
            return Double(integer)
        }
        return nil
    }

    public func requiredNumber(_ key: String) throws -> Double {
        guard let value = number(key) else {
            throw ToolFailure(ToolErrorCode.badArguments, "Missing or invalid '\(key)'.")
        }
        return value
    }

    /// `nil` when absent; throws when present with a non-number value.
    public func optionalNumber(_ key: String) throws -> Double? {
        guard has(key) else { return nil }
        guard let value = number(key) else {
            throw ToolFailure(ToolErrorCode.badArguments, "'\(key)' must be a number.")
        }
        return value
    }

    public func integer(_ key: String) -> Int? {
        guard let value = number(key) else { return nil }
        guard value >= Double(Int.min), value <= Double(Int.max) else { return nil }
        return Int(value.rounded())
    }

    public func bool(_ key: String) -> Bool? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        return value as? Bool
    }

    public func dictionary(_ key: String) -> [String: Any]? {
        guard let value = raw[key], !(value is NSNull) else { return nil }
        return value as? [String: Any]
    }
}
