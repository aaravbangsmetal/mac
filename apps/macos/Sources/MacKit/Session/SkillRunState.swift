import Foundation

/// The last structural notice from a skill replay. It never carries tool
/// arguments, screen text or typed content.
public struct SkillRunNotice: Equatable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// Pure helpers shared by the coordinator and the Skills pane.
public enum SkillRunState {
    /// Wire message asking the engine to replay a saved skill through the gate.
    public static func invocationMessage(name: String, parameters: [String: String]) -> [String: Any] {
        [
            "type": "skill.invoke",
            "name": name,
            "parameters": SkillParameters.trimmed(parameters),
        ]
    }

    /// Whether an engine notice belongs to skill replay.
    public static func isSkillNotice(code: String) -> Bool {
        code == "skill_blocked" || code == "skill_declined" || code == "skill_done"
            || code == "skill_failed" || code == "skill_cancelled" || code.hasPrefix("skill_")
    }

    /// Localized explanation key for a skill notice code, or nil to show only
    /// the engine's structural message.
    public static func explanationKey(for code: String) -> L10nKey? {
        switch code {
        case "skill_blocked":
            return .skillsNoticeBlocked
        case "skill_declined":
            return .skillsNoticeDeclined
        case "skill_failed":
            return .skillsNoticeFailed
        case "skill_done":
            return .skillsNoticeCompleted
        case "skill_cancelled", "cancelled":
            return .skillsNoticeCancelled
        default:
            return nil
        }
    }

    /// Normalizes a turn-done status into the notice code the pane shows when
    /// the engine did not send a more specific skill notice.
    public static func fallbackNoticeCode(forTurnStatus status: String) -> String {
        switch status {
        case "ok":
            return "skill_done"
        case "cancelled":
            return "skill_cancelled"
        default:
            return "skill_failed"
        }
    }
}
