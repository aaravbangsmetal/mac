import Foundation

/// The coordinator action for one parsed instant voice command.
public enum VoiceCommandAction: Equatable, Sendable {
    case openApp(String)
    case endSession
    case interrupt
    case hideNotch
    case showNotch
    case scroll(VoiceScrollDirection)
    case ignore
}

/// Pure routing rules for voice-flow events, kept separate from the
/// coordinator so session-state decisions can be checked without an engine,
/// windows or audio hardware.
public enum VoiceRouting {
    /// True only while a model turn is running.
    public static func isTurnActive(_ phase: NotchPhase) -> Bool {
        switch phase {
        case .thinking, .acting, .speaking:
            return true
        case .idle, .listening, .failed:
            return false
        }
    }

    /// Mid-turn partials are forwarded to the engine only during an open turn.
    public static func shouldSteer(phase: NotchPhase, sessionOpen: Bool) -> Bool {
        sessionOpen && isTurnActive(phase)
    }

    /// Barge-in and spoken cancel interrupt only a running turn, never a quiet
    /// or listening session.
    public static func shouldInterrupt(phase: NotchPhase, sessionOpen: Bool) -> Bool {
        sessionOpen && isTurnActive(phase)
    }

    /// Maps a local command to the coordinator's action.
    public static func action(for command: InstantCommand) -> VoiceCommandAction {
        switch command {
        case .openApp(let name):
            return .openApp(name)
        case .stopListening:
            return .endSession
        case .cancel:
            return .interrupt
        case .hideNotch:
            return .hideNotch
        case .showNotch:
            return .showNotch
        case .scroll(let direction):
            return .scroll(direction)
        case .none:
            return .ignore
        }
    }
}
