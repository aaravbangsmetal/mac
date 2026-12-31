import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Opaque, process-local identity for an observed window. Built from the
/// process id and the Accessibility window's CFHash; stable while the same
/// window is observed in this process and reveals no title or screen text.
public enum WindowIdentity {
    public static func make(pid: pid_t, windowHash: UInt) -> String {
        let pidPart = UInt64(UInt32(bitPattern: pid))
        return "win_" + ActionPolicy.fnv1a64Hex("\(pidPart):\(windowHash)")
    }

    public static func make(pid: pid_t, window: AXUIElement) -> String {
        make(pid: pid, windowHash: UInt(CFHash(window)))
    }
}

/// One screen_read's target binding. The token is opaque and single-read:
/// a later successful read or any invalidation replaces it, so an old token
/// can never authorize a target observed at another time.
public struct IssuedTargetToken: Equatable, Sendable {
    public let token: String
    public let processID: pid_t
    public let windowIdentity: String
    public let observationGeneration: UInt64
    public let readSerial: UInt64

    public init(
        token: String,
        processID: pid_t,
        windowIdentity: String,
        observationGeneration: UInt64,
        readSerial: UInt64
    ) {
        self.token = token
        self.processID = processID
        self.windowIdentity = windowIdentity
        self.observationGeneration = observationGeneration
        self.readSerial = readSerial
    }
}

/// Issues and validates target tokens bound to pid, window identity,
/// observation generation and a per-process nonce/read counter.
public enum TargetTokenPolicy {
    public static let prefix = "tt_"

    public static func issue(
        nonce: UInt64,
        readSerial: UInt64,
        processID: pid_t,
        windowIdentity: String,
        observationGeneration: UInt64
    ) -> IssuedTargetToken {
        let material = "\(nonce)|\(readSerial)|\(UInt32(bitPattern: processID))|\(windowIdentity)|\(observationGeneration)"
        return IssuedTargetToken(
            token: prefix + ActionPolicy.fnv1a64Hex(material),
            processID: processID,
            windowIdentity: windowIdentity,
            observationGeneration: observationGeneration,
            readSerial: readSerial
        )
    }

    /// Exact match against the binding issued for the current read. Optional
    /// live facts must agree when supplied; nil means that fact was not given.
    public static func matches(
        _ issued: IssuedTargetToken?,
        token: String,
        processID: pid_t? = nil,
        windowIdentity: String? = nil,
        observationGeneration: UInt64? = nil
    ) -> Bool {
        guard let issued, !token.isEmpty, issued.token == token else { return false }
        if let processID, issued.processID != processID { return false }
        if let windowIdentity, issued.windowIdentity != windowIdentity { return false }
        if let observationGeneration, issued.observationGeneration != observationGeneration { return false }
        return true
    }
}

/// A snapshot of the facts that identify a target window at one moment: the
/// frontmost process, the focused window, the display/scale and the shared
/// observation generation. Approvals are bound to a digest of arguments and
/// to this revision. If any of it changed before execution the approval is
/// stale and the action must not run.
public struct TargetRevision: Equatable, Sendable {
    public let frontmostPID: pid_t?
    public let windowKey: String
    public let observationGeneration: UInt64
    public let displayID: UInt32
    public let scale: Double

    public init(
        frontmostPID: pid_t?,
        windowKey: String,
        observationGeneration: UInt64,
        displayID: UInt32,
        scale: Double
    ) {
        self.frontmostPID = frontmostPID
        self.windowKey = windowKey
        self.observationGeneration = observationGeneration
        self.displayID = displayID
        self.scale = scale
    }
}

/// One user approval bound to the exact tool call and target revision shown in
/// the confirmation prompt. Single use: the coordinator consumes it only when
/// dispatching that call.
public struct ApprovalToken: Equatable, Sendable {
    public let id: String
    public let tool: String
    public let digest: String
    public let revision: TargetRevision

    public init(id: String, tool: String, digest: String, revision: TargetRevision) {
        self.id = id
        self.tool = tool
        self.digest = digest
        self.revision = revision
    }
}

/// Extra context passed from the coordinator into a tool call. Ordinary test
/// calls omit it.
public struct ToolExecutionContext: Sendable {
    public let actionID: String?
    public let approval: ApprovalToken?

    public let targetToken: String?

    public init(actionID: String? = nil, approval: ApprovalToken? = nil, targetToken: String? = nil) {
        self.targetToken = targetToken
        self.actionID = actionID
        self.approval = approval
    }
}

/// Small store of pending approvals keyed by action id. Pure value type so
/// cancellation and invalidation can be checked without an engine.
public struct ApprovalStore: Equatable, Sendable {
    private var tokens: [String: ApprovalToken] = [:]

    public init() {}

    public var count: Int { tokens.count }
    public var ids: [String] { Array(tokens.keys).sorted() }

    public mutating func store(_ token: ApprovalToken) {
        tokens[token.id] = token
    }

    public func token(for id: String) -> ApprovalToken? {
        tokens[id]
    }

    /// Returns and removes the token so an approval can never be replayed.
    public mutating func consume(id: String) -> ApprovalToken? {
        tokens.removeValue(forKey: id)
    }

    public mutating func remove(id: String) {
        tokens.removeValue(forKey: id)
    }

    public mutating func invalidateAll() {
        tokens.removeAll()
    }
}

/// Pure decision helpers shared by keyboard submission, browser tools, CLIs,
/// local commands, skills and MCP calls. The engine owns the asking-first
/// gate; this side owns the binding between a granted approval and the exact
/// effect/target the user agreed to.
public enum ActionPolicy {
    /// Stable, non-reversible digest of a tool name and its arguments. Keys are
    /// sorted so dictionary order never changes the result. No text is logged.
    public static func argumentsDigest(name: String, arguments: [String: Any]) -> String {
        var canonical = name
        canonical += "|"
        canonical += canonicalJSON(arguments)
        return fnv1a64Hex(canonical)
    }

    public static func makeApproval(
        id: String,
        name: String,
        arguments: [String: Any],
        revision: TargetRevision
    ) -> ApprovalToken {
        ApprovalToken(
            id: id,
            tool: name,
            digest: argumentsDigest(name: name, arguments: arguments),
            revision: revision
        )
    }

    /// Validates that a token still describes the call about to execute and
    /// that the target window, display and observation generation are
    /// unchanged. Returns a `target_changed` failure otherwise.
    public static func validate(
        _ token: ApprovalToken,
        name: String,
        arguments: [String: Any],
        current: TargetRevision
    ) -> Result<Void, ToolFailure> {
        guard token.tool == name,
              token.digest == argumentsDigest(name: name, arguments: arguments) else {
            return .failure(ToolFailure(
                ToolErrorCode.targetChanged,
                "The approved action changed before it ran."
            ))
        }
        guard token.revision == current else {
            return .failure(ToolFailure(
                ToolErrorCode.targetChanged,
                "The target window or display changed after you approved this action. Read the screen again."
            ))
        }
        return .success(())
    }

    /// Convenience for callers that only need the failure.
    public static func failure(
        _ token: ApprovalToken?,
        name: String,
        arguments: [String: Any],
        current: TargetRevision
    ) -> ToolFailure? {
        guard let token else { return nil }
        if case .failure(let failure) = validate(token, name: name, arguments: arguments, current: current) {
            return failure
        }
        return nil
    }

    /// Browser actions share the same rule. The browser bridge holds its own
    /// tab/document identity; until a call is allowed to run this checks the
    /// approval binding and that the observation generation did not move.
    public static func browserPrecondition(
        approval: ApprovalToken?,
        name: String,
        arguments: [String: Any],
        current: TargetRevision
    ) -> ToolFailure? {
        failure(approval, name: name, arguments: arguments, current: current)
    }

    // MARK: - Digest helpers

    static func canonicalJSON(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let string = value as? String {
            return quoted(string)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            let double = number.doubleValue
            if !double.isFinite { return "null" }
            if double == double.rounded(), abs(double) < 1e15 {
                return String(Int64(double))
            }
            return String(double)
        }
        if let array = value as? [Any] {
            return "[" + array.map(canonicalJSON).joined(separator: ",") + "]"
        }
        if let dictionary = value as? [String: Any] {
            let keys = dictionary.keys.sorted()
            let parts = keys.map { key in
                quoted(key) + ":" + canonicalJSON(dictionary[key] as Any)
            }
            return "{" + parts.joined(separator: ",") + "}"
        }
        return quoted(String(describing: value))
    }

    private static func quoted(_ raw: String) -> String {
        var out = "\""
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    static func fnv1a64Hex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
