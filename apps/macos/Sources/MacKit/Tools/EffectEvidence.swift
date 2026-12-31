import Foundation

/// Structured evidence for the claimed effect of a mutating tool. The engine
/// keeps dispatch status and effect status separate; this is the app's share
/// of that record. It never carries screen text or typed content.
public struct EffectEvidence: Equatable, Sendable {
    public enum Status: String, Sendable, Equatable {
        case verified
        case contradicted
        case unknown
    }

    public enum Kind: String, Sendable, Equatable {
        case axValue = "ax_value"
        case selection
        case window
        case visual
        case none
    }

    public let status: Status
    public let evidence: Kind

    public init(status: Status, evidence: Kind) {
        self.status = status
        self.evidence = evidence
    }

    public var dictionary: [String: Any] {
        [
            "status": status.rawValue,
            "evidence": evidence.rawValue,
        ]
    }

    public static func verified(_ kind: Kind) -> EffectEvidence {
        EffectEvidence(status: .verified, evidence: kind)
    }

    public static func contradicted(_ kind: Kind) -> EffectEvidence {
        EffectEvidence(status: .contradicted, evidence: kind)
    }

    public static func unknown(_ kind: Kind = .none) -> EffectEvidence {
        EffectEvidence(status: .unknown, evidence: kind)
    }

    /// Compares a readable value before and after an action. Identical values
    /// contradict a change; a missing side leaves the effect unknown so a
    /// global input event is never reported as verified.
    public static func compare(
        before: String?,
        after: String?,
        kind: Kind = .axValue
    ) -> EffectEvidence {
        guard let before, let after else { return .unknown(kind) }
        return before == after ? .contradicted(kind) : .verified(kind)
    }

    /// Compares an observed value with the value the action intended to set.
    public static func expect(
        _ expected: String,
        actual: String?,
        before: String?,
        kind: Kind = .axValue
    ) -> EffectEvidence {
        guard let actual else { return .unknown(kind) }
        if actual == expected { return .verified(kind) }
        if let before, actual == before { return .contradicted(kind) }
        return .contradicted(kind)
    }
}
