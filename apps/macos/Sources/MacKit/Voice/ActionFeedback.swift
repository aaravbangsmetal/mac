import AVFoundation
import Foundation

/// Optional spoken feedback for actions. Off by default.
///
/// Only three fixed, localized state words can ever be spoken. No request,
/// reply, screen text or other private content passes through this type.
@MainActor
public final class ActionFeedback {
    public enum Kind: String, CaseIterable, Sendable {
        case completed
        case failed
        case stopped
    }

    public static let shared = ActionFeedback()

    private let synthesizer = AVSpeechSynthesizer()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether the user enabled action feedback.
    public var isEnabled: Bool {
        defaults.bool(forKey: VoicePreferenceKey.actionFeedback)
    }

    /// Fixed localization key for a feedback state. Never derived from input.
    public static func spokenTextKey(for kind: Kind) -> L10nKey {
        switch kind {
        case .completed: .feedbackCompleted
        case .failed: .feedbackFailed
        case .stopped: .feedbackStopped
        }
    }

    /// Speaks the fixed state word for `kind` when feedback is enabled and a
    /// language is active. Reads nothing else.
    public func announce(_ kind: Kind) {
        guard isEnabled else { return }
        let language = L10n.shared.language
        let text = L10n.translation(for: Self.spokenTextKey(for: kind), language: language)
        guard !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        if let voice = AVSpeechSynthesisVoice(language: language.localeIdentifier) {
            utterance.voice = voice
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        _ = synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    public func stop() {
        _ = synthesizer.stopSpeaking(at: .immediate)
    }
}
