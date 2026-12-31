import Foundation

/// Progress status of the current notch step label.
public enum StepStatus: String, Sendable, Equatable {
    case running
    case done
    case failed

    public init(raw: String?) {
        switch raw?.lowercased() {
        case "done": self = .done
        case "failed": self = .failed
        default: self = .running
        }
    }
}

/// A safe, structural notice from the engine. Never carries keys or content.
public struct NoticeState: Equatable, Sendable {
    public var code: String
    public var message: String
    public var open: String?

    public init(code: String, message: String, open: String? = nil) {
        self.code = code
        self.message = message
        self.open = open
    }
}

/// Where a notice's Open Settings button should land.
public enum NoticeOpenTarget: String, Equatable, Sendable {
    case brains
    case permissions
    case settings

    public init?(open: String?) {
        guard let open = open?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !open.isEmpty else {
            return nil
        }
        switch open {
        case "brains": self = .brains
        case "permissions": self = .permissions
        case "settings", "general": self = .settings
        default: return nil
        }
    }
}

/// Pure presentation helpers for confirmation prompts.
public enum ConfirmationPrompt {
    /// One-line question shown in the notch above Deny/Allow.
    public static func question(for request: ConfirmationRequest) -> String {
        let reason = request.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reason.isEmpty {
            if reason.hasSuffix("?") || reason.hasSuffix(".") || reason.hasSuffix("!") {
                return reason
            }
            return reason + "?"
        }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Allow this action?" : "Allow \(name)?"
    }

    /// Compact, deterministic rendering of tool arguments for the notch.
    public static func argumentsText(_ arguments: [String: Any]) -> String {
        guard !arguments.isEmpty else { return "{}" }
        guard JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(
                  withJSONObject: arguments,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

/// A tool invocation requested by the engine.
public struct ToolCallRequest: @unchecked Sendable, Equatable {
    public let id: String
    public let name: String
    public let arguments: [String: Any]

    public let targetToken: String?

    public init(id: String, name: String, arguments: [String: Any], targetToken: String? = nil) {
        self.targetToken = targetToken
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public static func == (lhs: ToolCallRequest, rhs: ToolCallRequest) -> Bool {
        lhs.id == rhs.id
            && lhs.targetToken == rhs.targetToken
            && lhs.name == rhs.name
            && (lhs.arguments as NSDictionary).isEqual(to: rhs.arguments)
    }
}

/// Maps protocol state names to the visible notch phases.
public enum NotchPhaseMapper {
    public static func phase(for raw: String) -> NotchPhase? {
        switch raw {
        case "idle": return .idle
        case "listening": return .listening
        case "thinking": return .thinking
        case "acting": return .acting
        case "speaking": return .speaking
        case "failed": return .failed
        default: return nil
        }
    }
}

/// Observable-by-value state of the notch and session.
public struct SessionState: Equatable, Sendable {
    public var phase: NotchPhase = .idle
    public var sessionOpen: Bool = false
    public var stepLabel: String?
    public var stepStatus: StepStatus?
    public var streamingAnswer: String = ""
    public var answer: String?
    public var line: String?
    public var notice: NoticeState?
    public var confirmation: ConfirmationRequest?
    public var level: Float = 0
    public var muted: Bool = false
    public var partialText: String = ""
    public var hasKey: Bool?
    public var lastTurnStatus: String?

    public init() {}
}

/// Side effects the coordinator performs after a reducer transition.
public enum SessionEffect: Equatable, Sendable {
    case streamAnswer(String)
    case showAnswer(String)
    case toolCall(ToolCallRequest)
    case clearEphemeral
    case turnDone(String)
}

/// Pure state machine for engine events and local session actions. It performs
/// no I/O so the transitions can be checked without windows or an engine.
public struct SessionReducer: Sendable {
    public var state: SessionState

    public init(state: SessionState = SessionState()) {
        self.state = state
    }

    @discardableResult
    public mutating func apply(_ message: RawMessage) -> [SessionEffect] {
        apply(type: message.type, fields: message.dictionary)
    }

    @discardableResult
    public mutating func apply(type: String, fields: [String: Any] = [:]) -> [SessionEffect] {
        switch type {
        case "configured":
            if let hasKey = fields["has_key"] as? Bool {
                state.hasKey = hasKey
            }
            return []

        case "state":
            guard let raw = fields["state"] as? String,
                  let phase = NotchPhaseMapper.phase(for: raw) else {
                return []
            }
            return applyPhase(phase)

        case "step":
            if let label = fields["label"] as? String {
                state.stepLabel = label
            }
            state.stepStatus = StepStatus(raw: fields["status"] as? String)
            return []

        case "say.delta":
            guard let text = fields["text"] as? String, !text.isEmpty else { return [] }
            state.streamingAnswer.append(text)
            return [.streamAnswer(state.streamingAnswer)]

        case "say":
            let text = fields["text"] as? String ?? ""
            state.answer = text
            state.streamingAnswer = ""
            state.line = nil
            return [.showAnswer(text)]

        case "tool.call":
            // Every call with an id must be answered, even if the rest of the
            // message is malformed; the tool layer turns an empty or unknown
            // name into an error result instead of leaving the engine waiting.
            guard let id = fields["id"] as? String else { return [] }
            let name = fields["name"] as? String ?? ""
            let arguments = fields["arguments"] as? [String: Any] ?? [:]
            return [.toolCall(ToolCallRequest(id: id, name: name, arguments: arguments, targetToken: fields["target_token"] as? String))]

        case "confirm":
            guard let id = fields["id"] as? String else { return [] }
            let name = fields["name"] as? String ?? ""
            let reason = fields["reason"] as? String ?? ""
            let arguments = fields["arguments"] as? [String: Any] ?? [:]
            state.confirmation = ConfirmationRequest(
                id: id,
                name: name,
                reason: reason,
                argumentsText: ConfirmationPrompt.argumentsText(arguments)
            )
            return []

        case "notice":
            let code = fields["code"] as? String ?? "error"
            let message = fields["message"] as? String ?? ""
            let open = fields["open"] as? String
            state.notice = NoticeState(code: code, message: message, open: open)
            return []

        case "turn.done":
            let status = fields["status"] as? String ?? "ok"
            return applyTurnDone(status: status)

        default:
            return []
        }
    }

    private mutating func applyPhase(_ phase: NotchPhase) -> [SessionEffect] {
        switch phase {
        case .idle:
            state.phase = .idle
            state.sessionOpen = false
            state.stepLabel = nil
            state.stepStatus = nil
            state.streamingAnswer = ""
            state.confirmation = nil
            state.notice = nil
            state.line = nil
            state.partialText = ""
            state.level = 0
            return [.clearEphemeral]

        case .listening:
            state.phase = .listening
            state.sessionOpen = true
            state.stepLabel = nil
            state.stepStatus = nil
            state.confirmation = nil
            state.partialText = ""
            state.level = 0
            // The notice and transient "Done" line stay visible while listening.
            return []

        case .thinking, .acting, .speaking:
            state.phase = phase
            state.sessionOpen = true
            state.partialText = ""
            state.line = nil
            return []

        case .failed:
            state.phase = .failed
            return []
        }
    }

    private mutating func applyTurnDone(status: String) -> [SessionEffect] {
        state.lastTurnStatus = status
        state.stepLabel = nil
        state.stepStatus = nil
        state.confirmation = nil
        state.streamingAnswer = ""
        state.partialText = ""
        state.level = 0

        switch status {
        case "ok":
            state.line = state.answer != nil ? "Done" : nil
        case "failed":
            state.line = state.notice == nil ? "Failed" : nil
        default:
            state.line = nil
        }

        state.phase = state.sessionOpen ? .listening : .idle
        return [.turnDone(status)]
    }

    // MARK: - Local actions

    public mutating func markSessionStarted() {
        state.sessionOpen = true
        state.phase = .listening
        state.stepLabel = nil
        state.stepStatus = nil
        state.confirmation = nil
        state.streamingAnswer = ""
        state.partialText = ""
        state.line = nil
        state.level = 0
        state.answer = nil
    }

    public mutating func markSessionStopped() {
        state.sessionOpen = false
        state.phase = .idle
        state.stepLabel = nil
        state.stepStatus = nil
        state.confirmation = nil
        state.streamingAnswer = ""
        state.partialText = ""
        state.line = nil
        state.level = 0
        state.notice = nil
        state.answer = nil
    }

    public mutating func beginTurn() {
        state.phase = .thinking
        state.stepLabel = nil
        state.stepStatus = nil
        state.confirmation = nil
        state.streamingAnswer = ""
        state.partialText = ""
        state.line = nil
        state.answer = nil
        state.level = 0
        state.notice = nil
    }

    public mutating func beginInterrupt() {
        state.phase = state.sessionOpen ? .listening : .idle
        state.stepLabel = nil
        state.stepStatus = nil
        state.confirmation = nil
        state.streamingAnswer = ""
        state.partialText = ""
        state.line = nil
        state.level = 0
    }

    public mutating func notePartial(_ text: String) {
        state.partialText = text
    }

    public mutating func setLevel(_ level: Float) {
        let safe = level.isFinite ? level : 0
        state.level = min(max(safe, 0), 1)
    }

    public mutating func setMuted(_ muted: Bool) {
        state.muted = muted
    }

    public mutating func clearConfirmation(id: String? = nil) {
        if let id {
            if state.confirmation?.id == id {
                state.confirmation = nil
            }
        } else {
            state.confirmation = nil
        }
    }

    public mutating func clearNotice() {
        state.notice = nil
    }

    public mutating func clearLine() {
        state.line = nil
    }
}
