import Foundation

/// Verifies a scroll against the scroller position that was readable before
/// and after. Scrolling down/right must increase the scroller value; up/left
/// must decrease it. Unreadable positions stay unknown, never verified.
public enum ScrollVerifier {
    public static func expectedSign(_ direction: ScrollDirection) -> Double {
        switch direction {
        case .down, .right: return 1
        case .up, .left: return -1
        }
    }

    public static func evidence(
        before: Double?,
        after: Double?,
        direction: ScrollDirection
    ) -> EffectEvidence {
        guard let before, let after, before.isFinite, after.isFinite else {
            return .unknown(.axValue)
        }
        let delta = after - before
        if abs(delta) < 0.0001 { return .contradicted(.axValue) }
        return delta * expectedSign(direction) > 0 ? .verified(.axValue) : .contradicted(.axValue)
    }
}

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

    /// Verifies one named structural expectation (for example selected=true
    /// or expanded=false). Mere difference between before and after is never
    /// verified: the post-action state must equal `expected` and differ from
    /// a readable pre-action state. A mismatch or unchanged state contradicts;
    /// an unreadable side stays unknown.
    public static func state(
        expected: Bool,
        before: Bool?,
        after: Bool?,
        kind: Kind = .selection
    ) -> EffectEvidence {
        guard let before, let after else { return .unknown(kind) }
        guard after == expected, after != before else { return .contradicted(kind) }
        return .verified(kind)
    }

    /// Specific expectation for AXSelected. It is not enough for selection to
    /// flip; the resulting value must be the expected one.
    public static func selected(
        expected: Bool,
        before: Bool?,
        after: Bool?
    ) -> EffectEvidence {
        state(expected: expected, before: before, after: after, kind: .selection)
    }

    /// Specific expectation for AXExpanded (or disclosure level). An unrelated
    /// state change never verifies expansion or collapse.
    public static func expanded(
        expected: Bool,
        before: Bool?,
        after: Bool?
    ) -> EffectEvidence {
        state(expected: expected, before: before, after: after, kind: .axValue)
    }

    /// Verifies that the named option is the observed current choice. The
    /// available labels come from the live menu, never a fixed catalog.
    public static func choice(
        wanted: String,
        available: [String],
        observed: String?
    ) -> EffectEvidence {
        let target = wanted.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, !available.isEmpty else { return .unknown(.selection) }
        guard let observed else { return .unknown(.selection) }
        let current = observed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if current.isEmpty { return .unknown(.selection) }
        if current == target { return .verified(.selection) }
        if available.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == current }) {
            return .contradicted(.selection)
        }
        return .unknown(.selection)
    }
}
