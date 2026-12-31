import Foundation

/// Pure decision for cancelling assistant work when the person using the Mac
/// physically touches the keyboard or mouse. Kept separate from the
/// coordinator so the rule can be checked without windows, an engine or real
/// input events.
///
/// A physical interruption only cancels a session that has assistant work in
/// flight. A quiet listening session, a pending Allow/Deny confirmation and a
/// short window right after the user clicked or typed in the app's own UI are
/// never treated as an interruption.
public enum PhysicalInputInterruption {
    public static func shouldCancel(
        sessionOpen: Bool,
        phase: NotchPhase,
        hasConfirmation: Bool,
        hasActiveExecutions: Bool,
        suppressed: Bool,
        armed: Bool,
        detected: Bool
    ) -> Bool {
        guard sessionOpen, !hasConfirmation, !suppressed, armed, detected else {
            return false
        }
        guard hasActiveExecutions || VoiceRouting.isTurnActive(phase) else {
            return false
        }
        return true
    }
}
