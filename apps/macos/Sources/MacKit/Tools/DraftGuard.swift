import CoreGraphics
import Foundation

/// Identifies the intended editor independently of its draft text: process,
/// window, focused control role/title and frame. Used to notice when focus
/// moved to another field or another window before writing.
public struct EditorIdentity: Equatable, Sendable {
    public let pid: pid_t?
    public let windowTitle: String
    public let role: String
    public let title: String
    public let frame: CGRect

    public init(pid: pid_t?, windowTitle: String, role: String, title: String, frame: CGRect) {
        self.pid = pid
        self.windowTitle = windowTitle
        self.role = role
        self.title = title
        self.frame = frame
    }
}

/// Pure draft safety rules: expected-value comparison, editor identity,
/// operation planning and effect classification.
public enum DraftGuard {
    /// The field's current value must still match the value observed when the
    /// target was read before replacing it. Missing readings skip the check;
    /// snapshots clipped with an ellipsis are not compared.
    public static func expectedMatches(current: String?, expected: String?) -> Bool {
        guard let expected else { return true }
        guard let current else { return true }
        if expected.count >= 400, expected.hasSuffix("…") { return true }
        return current == expected
    }

    public static func identityMatches(intended: EditorIdentity, current: EditorIdentity?) -> Bool {
        guard let current else { return false }
        guard intended.pid == current.pid else { return false }
        guard intended.windowTitle == current.windowTitle else { return false }
        guard intended.role == current.role else { return false }
        guard intended.title == current.title else { return false }
        return abs(intended.frame.origin.x - current.frame.origin.x) <= 4
            && abs(intended.frame.origin.y - current.frame.origin.y) <= 4
            && abs(intended.frame.width - current.frame.width) <= 4
            && abs(intended.frame.height - current.frame.height) <= 4
    }

    /// Effect evidence for a replacement/assignment that intended `expected`.
    public static func effectAfterWrite(before: String?, expected: String, actual: String?) -> EffectEvidence {
        guard let actual else { return .unknown(.axValue) }
        if actual == expected { return .verified(.axValue) }
        return .contradicted(.axValue)
    }

    /// Effect evidence for typing into an existing value (append at caret).
    public static func effectAfterInsert(before: String?, typed: String, after: String?) -> EffectEvidence {
        guard let before, let after else { return .unknown(.axValue) }
        if after == before { return .contradicted(.axValue) }
        if after == before + typed { return .verified(.axValue) }
        if !after.isEmpty {
            return .verified(.axValue)
        }
        return .unknown(.axValue)
    }
}

/// The ordered keyboard steps for `ui_type` and `ui_set_value` fallbacks. A
/// draft-only request (`enter: false`) never contains a Return step.
public enum DraftPlan {
    public enum Step: Equatable, Sendable {
        case selectAll
        case delete
        case type(String)
        case pressReturn
    }

    public static func steps(text: String, replace: Bool, enter: Bool) -> [Step] {
        var steps: [Step] = []
        if replace {
            steps.append(.selectAll)
            if text.isEmpty {
                steps.append(.delete)
            } else {
                steps.append(.type(text))
            }
        } else if !text.isEmpty {
            steps.append(.type(text))
        }
        if enter {
            steps.append(.pressReturn)
        }
        return steps
    }

    public static func sendsReturn(enter: Bool) -> Bool {
        enter
    }
}
