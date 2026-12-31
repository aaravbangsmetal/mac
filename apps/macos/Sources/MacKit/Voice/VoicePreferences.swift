import Foundation

/// UserDefaults keys owned by the voice settings UI and voice layer.
public enum VoicePreferenceKey {
    /// Selected microphone UID; empty means the system default input.
    public static let inputDeviceUID = "mac.inputDeviceUID"
    /// Require the wake phrase before each spoken request.
    public static let requireWakePhrase = "mac.requireWakePhrase"
    /// Ignore open-mic side conversation; requires the wake phrase.
    public static let ignoreSideConversation = "mac.ignoreSideConversation"
    /// `SpeechBackendPreference` raw value: automatic, appleOnDevice or modelPack.
    public static let speechEngine = "mac.speechEnginePreference"
    /// Optional subtle action feedback (fixed words only, never private text).
    public static let actionFeedback = "mac.actionFeedback"
    /// Advisory speaker preference filter; never authorizes an action.
    public static let speakerFilter = "mac.speakerFilterEnabled"
}

/// Snapshot of the voice preferences stored in UserDefaults.
public struct VoicePreferences: Equatable, Sendable {
    public var inputDeviceUID: String
    public var requireWakePhrase: Bool
    public var ignoreSideConversation: Bool
    public var speechEngine: SpeechBackendPreference
    public var actionFeedbackEnabled: Bool
    public var speakerFilterEnabled: Bool

    public init(
        inputDeviceUID: String = "",
        requireWakePhrase: Bool = false,
        ignoreSideConversation: Bool = false,
        speechEngine: SpeechBackendPreference = .automatic,
        actionFeedbackEnabled: Bool = false,
        speakerFilterEnabled: Bool = false
    ) {
        self.inputDeviceUID = inputDeviceUID
        self.requireWakePhrase = requireWakePhrase
        self.ignoreSideConversation = ignoreSideConversation
        self.speechEngine = speechEngine
        self.actionFeedbackEnabled = actionFeedbackEnabled
        self.speakerFilterEnabled = speakerFilterEnabled
    }

    public init(defaults: UserDefaults) {
        let uid = defaults.string(forKey: VoicePreferenceKey.inputDeviceUID) ?? ""
        self.inputDeviceUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requireWakePhrase = defaults.bool(forKey: VoicePreferenceKey.requireWakePhrase)
        self.ignoreSideConversation = defaults.bool(forKey: VoicePreferenceKey.ignoreSideConversation)
        let engineRaw = defaults.string(forKey: VoicePreferenceKey.speechEngine) ?? ""
        self.speechEngine = SpeechBackendPreference(rawValue: engineRaw) ?? .automatic
        self.actionFeedbackEnabled = defaults.bool(forKey: VoicePreferenceKey.actionFeedback)
        self.speakerFilterEnabled = defaults.bool(forKey: VoicePreferenceKey.speakerFilter)
    }

    /// True when open-mic listening is disabled by either listening option.
    public var requiresWake: Bool {
        requireWakePhrase || ignoreSideConversation
    }

    /// Persists all preferences. Used by checks and centralized migrations.
    public func save(to defaults: UserDefaults) {
        defaults.set(inputDeviceUID, forKey: VoicePreferenceKey.inputDeviceUID)
        defaults.set(requireWakePhrase, forKey: VoicePreferenceKey.requireWakePhrase)
        defaults.set(ignoreSideConversation, forKey: VoicePreferenceKey.ignoreSideConversation)
        defaults.set(speechEngine.rawValue, forKey: VoicePreferenceKey.speechEngine)
        defaults.set(actionFeedbackEnabled, forKey: VoicePreferenceKey.actionFeedback)
        defaults.set(speakerFilterEnabled, forKey: VoicePreferenceKey.speakerFilter)
    }
}
