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

    /// `user.partial` payload with the optional additive fields the engine uses
    /// to correlate utterance revisions: `utterance_id`, `revision`,
    /// `stable_prefix` and `final`.
    public static func partialMessage(for event: VoiceTranscriptEvent) -> [String: Any] {
        var message = event.protocolFields
        message["type"] = "user.partial"
        message["text"] = event.text
        message["final"] = false
        return message
    }

    /// `user.final` payload carrying the same additive correlation fields and
    /// the final boundary. The engine dedupes repeated finals by utterance id
    /// and revision; Swift sends each final boundary once.
    public static func finalMessage(for event: VoiceTranscriptEvent, source: String = "voice") -> [String: Any] {
        var message = event.protocolFields
        message["type"] = "user.final"
        message["text"] = event.text
        message["source"] = source
        message["final"] = true
        return message
    }

    /// Spoken instant commands that would act on the desktop are never
    /// executed directly by the app. They become an ordinary engine request
    /// so the local gate and tool catalog decide whether any action runs.
    public static func requestText(for action: VoiceCommandAction) -> String? {
        switch action {
        case .openApp(let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "open \(trimmed)"
        case .scroll(let direction):
            return "scroll \(direction.rawValue)"
        case .endSession, .interrupt, .hideNotch, .showNotch, .ignore:
            return nil
        }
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


/// Bounded last-writer gate for transcript revisions and final boundaries.
///
/// The voice layer already guarantees one final per utterance; the engine and
/// the coordinator can apply the same rule defensively so a repeated or stale
/// event never starts a second turn or repeats an action.
public struct VoiceTranscriptGate: Sendable {
    private var currentUtteranceID: String?
    private var lastRevision = 0
    private var finalized: [String] = []
    private let historyLimit: Int

    public init(historyLimit: Int = 8) {
        self.historyLimit = max(1, historyLimit)
    }

    public mutating func accepts(_ event: VoiceTranscriptEvent) -> Bool {
        if finalized.contains(event.utteranceID) { return false }
        if event.utteranceID == currentUtteranceID {
            guard event.revision > lastRevision else { return false }
        } else {
            currentUtteranceID = event.utteranceID
        }
        lastRevision = event.revision
        if event.isFinal {
            finalized.append(event.utteranceID)
            if finalized.count > historyLimit {
                finalized.removeFirst(finalized.count - historyLimit)
            }
        }
        return true
    }

    public mutating func reset() {
        currentUtteranceID = nil
        lastRevision = 0
        finalized = []
    }
}
