import Foundation
import MacKit

/// Checks for voice preferences, visible-name correction, stop controls,
/// permission outcomes, microphone discovery, the optional speaker filter,
/// action feedback wording and transcript protocol payloads. No microphone,
/// audio output, TCC prompt or network is touched.
enum VoiceListeningChecks {
    @MainActor
    static func register() {
        check("voice.preferences") { try await checkPreferences() }
        check("voice.visible-corrector") { try await checkVisibleCorrector() }
        check("voice.stop-controls") { try await checkStopControls() }
        check("voice.permission-loss") { try await checkPermissionLoss() }
        check("voice.input-devices") { try await checkInputDevices() }
        check("voice.speaker-features") { try await checkSpeakerFeatures() }
        check("voice.action-feedback") { try await checkActionFeedback() }
        check("voice.transcript-routing") { try await checkTranscriptRouting() }
    }

    // MARK: - Preferences

    @MainActor
    private static func checkPreferences() async throws {
        let suite = "mac.voice.prefs.checks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not create defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = VoicePreferences(defaults: defaults)
        try expectEqual(fresh, VoicePreferences(), "fresh defaults match the default preferences")
        try expectEqual(fresh.inputDeviceUID, "", "default microphone is the system default")
        try expectEqual(fresh.speechEngine, .automatic, "automatic engine by default")
        try expectEqual(fresh.requireWakePhrase, false, "wake phrase is optional by default")
        try expectEqual(fresh.ignoreSideConversation, false, "open-mic side conversation is accepted by default")
        try expectEqual(fresh.actionFeedbackEnabled, false, "action feedback is off by default")
        try expectEqual(fresh.speakerFilterEnabled, false, "speaker filter is off by default")
        try expect(!fresh.requiresWake, "fresh defaults do not require the wake phrase")
        try expectEqual(VoicePreferenceKey.inputDeviceUID, "mac.inputDeviceUID", "device UID key")
        try expectEqual(VoicePreferenceKey.requireWakePhrase, "mac.requireWakePhrase", "wake key")
        try expectEqual(VoicePreferenceKey.ignoreSideConversation, "mac.ignoreSideConversation", "side conversation key")
        try expectEqual(VoicePreferenceKey.speechEngine, "mac.speechEnginePreference", "engine key")
        try expectEqual(VoicePreferenceKey.actionFeedback, "mac.actionFeedback", "feedback key")
        try expectEqual(VoicePreferenceKey.speakerFilter, "mac.speakerFilterEnabled", "filter key")

        let saved = VoicePreferences(
            inputDeviceUID: "  device-uid  ",
            requireWakePhrase: true,
            ignoreSideConversation: true,
            speechEngine: .modelPack,
            actionFeedbackEnabled: true,
            speakerFilterEnabled: true
        )
        saved.save(to: defaults)
        let loaded = VoicePreferences(defaults: defaults)
        try expectEqual(loaded.inputDeviceUID, "device-uid", "device UID is trimmed on load")
        try expectEqual(loaded.requireWakePhrase, true, "wake flag persisted")
        try expectEqual(loaded.ignoreSideConversation, true, "side conversation flag persisted")
        try expectEqual(loaded.speechEngine, .modelPack, "engine preference persisted")
        try expectEqual(loaded.actionFeedbackEnabled, true, "action feedback persisted")
        try expectEqual(loaded.speakerFilterEnabled, true, "speaker filter persisted")
        try expect(loaded.requiresWake, "either listening option requires wake")

        let onlySide = VoicePreferences(ignoreSideConversation: true)
        try expect(onlySide.requiresWake, "side-conversation option implies wake gating")
        let onlyWake = VoicePreferences(requireWakePhrase: true)
        try expect(onlyWake.requiresWake, "wake option requires wake")
        try expect(!VoicePreferences().requiresWake, "off by default")

        defaults.set("not-an-engine", forKey: VoicePreferenceKey.speechEngine)
        try expectEqual(VoicePreferences(defaults: defaults).speechEngine, .automatic, "unknown engine falls back to automatic")
    }

    // MARK: - Visible names

    @MainActor
    private static func checkVisibleCorrector() async throws {
        let visible = "System Settings\nNotes\nSafari\nBare Core"
        try expectEqual(
            VisibleNameCorrector.correct(text: "open nots", visibleText: visible),
            "open Notes",
            "one-edit miss hears the visible label with exact casing"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "open safary please", visibleText: visible),
            "open Safari please",
            "punctuation and surrounding words are preserved"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "show me system setings", visibleText: visible),
            "show me System Settings",
            "multiple words corrected independently"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "open Safari", visibleText: visible),
            "open Safari",
            "already-correct text is unchanged"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "tell me a story", visibleText: visible),
            "tell me a story",
            "unrelated words are unchanged"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "open the Notes.", visibleText: visible),
            "open the Notes.",
            "punctuation after a label stays"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "open nots", visibleText: ""),
            "open nots",
            "empty visible text is a no-op"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "quit Bam", visibleText: visible),
            "quit Bam",
            "words shorter than four letters are never corrected"
        )
        // "care" is one edit from both "bare" and "core": ambiguous, so unchanged.
        try expectEqual(
            VisibleNameCorrector.correct(text: "care", visibleText: "Bare Core"),
            "care",
            "a tie between visible labels is left alone"
        )
        try expectEqual(
            VisibleNameCorrector.correct(text: "quixotic", visibleText: visible),
            "quixotic",
            "words farther than two edits are unchanged"
        )
        try expectEqual(VisibleNameCorrector.editDistance("form", "from", limit: 2), 1, "adjacent transposition is one edit")
        try expectEqual(VisibleNameCorrector.editDistance("notes", "notes", limit: 2), 0, "identical words have zero distance")
        try expect(VisibleNameCorrector.editDistance("abc", "xyz", limit: 2) > 2, "distance is capped past the limit")
    }

    // MARK: - Stop controls

    @MainActor
    private static func checkStopControls() async throws {
        try expectEqual(StopControlRouter.parse("stop talking"), .stopSpeaking, "stop talking")
        try expectEqual(StopControlRouter.parse("Quiet!"), .stopSpeaking, "quiet with punctuation")
        try expectEqual(StopControlRouter.parse("shush"), .stopSpeaking, "shush")
        try expectEqual(StopControlRouter.parse("be quiet please"), .stopSpeaking, "polite be quiet")
        try expectEqual(StopControlRouter.parse("Stop talking right now"), .stopSpeaking, "trailing filler")
        try expectEqual(StopControlRouter.parse("stop listening"), .stopListening, "stop listening")
        try expectEqual(StopControlRouter.parse("Stop listening, please."), .stopListening, "polite stop listening")
        try expect(StopControlRouter.parse("quiet the fan") == nil, "a request containing quiet is not a control")
        try expect(StopControlRouter.parse("stop listening and hide the notch") == nil, "command sequences are not whole stop controls")
        try expect(StopControlRouter.parse("open calculator") == nil, "ordinary requests are not stop controls")
        try expect(StopControlRouter.parse("") == nil, "empty text is not a stop control")
    }

    // MARK: - Permissions

    @MainActor
    private static func checkPermissionLoss() async throws {
        try expectEqual(
            VoiceController.permissionErrorCode(microphoneGranted: false, speechGranted: true, speechRequired: true),
            "permission_denied",
            "lost microphone permission blocks voice"
        )
        try expectEqual(
            VoiceController.permissionErrorCode(microphoneGranted: true, speechGranted: false, speechRequired: true),
            "permission_denied",
            "lost speech permission blocks the Apple backend"
        )
        try expectEqual(
            VoiceController.permissionErrorCode(microphoneGranted: true, speechGranted: false, speechRequired: false),
            nil,
            "local pack does not need Speech permission"
        )
        try expectEqual(
            VoiceController.permissionErrorCode(microphoneGranted: true, speechGranted: true, speechRequired: true),
            nil,
            "all permissions present"
        )
        try expectEqual(SpeechBackendErrorCode.notAuthorized.rawValue, "not_authorized", "stable error code")
        try expectEqual(SpeechBackendErrorCode.packRuntimeMissing.rawValue, "pack_runtime_missing", "stable pack code")
    }

    // MARK: - Input devices

    @MainActor
    private static func checkInputDevices() async throws {
        let devices = AudioInputDevices.list()
        var seen = Set<String>()
        var defaults = 0
        for device in devices {
            try expect(!device.uid.isEmpty, "device UID is not empty")
            try expect(!device.name.isEmpty, "device name is not empty")
            try expectEqual(device.id, device.uid, "id is the UID")
            try expect(seen.insert(device.uid).inserted, "device UIDs are unique")
            if device.isDefault { defaults += 1 }
        }
        try expect(defaults <= 1, "at most one default input")
        if let first = devices.first {
            try expect(first.isDefault, "the default input is listed first when present")
        }
        try expect(AudioInputDevices.deviceID(forUID: "") == nil, "empty UID has no device")
        try expect(AudioInputDevices.deviceID(forUID: "missing-device-uid") == nil, "unknown UID has no device")
    }

    // MARK: - Speaker filter

    @MainActor
    private static func checkSpeakerFeatures() async throws {
        let low = sine(frequency: 220, amplitude: 0.2, count: 8_000)
        let high = sine(frequency: 2_200, amplitude: 0.2, count: 8_000)
        let silence = [Float](repeating: 0, count: 8_000)

        let first = try require(SpeakerFeatureExtractor.extract(samples: low, sampleRate: 16_000), "voiced feature vector")
        try expect(first.isValid, "feature vector has the expected dimension and finite values")
        try expectEqual(first.values.count, 12, "12 features")
        let second = try require(SpeakerFeatureExtractor.extract(samples: low, sampleRate: 16_000), "second extraction")
        try expectEqual(first, second, "feature extraction is deterministic")
        let other = try require(SpeakerFeatureExtractor.extract(samples: high, sampleRate: 16_000), "high tone features")
        try expect(first != other, "different speech bands produce different features")
        try expect(SpeakerFeatureExtractor.extract(samples: silence, sampleRate: 16_000) == nil, "silence has no features")
        try expect(SpeakerFeatureExtractor.extract(samples: [0.1, 0.1], sampleRate: 16_000) == nil, "too few samples has no features")
        try expect(SpeakerFeatureExtractor.extract(samples: low, sampleRate: 0) == nil, "invalid sample rate has no features")

        let profile = SpeakerProfile(createdAt: Date(timeIntervalSince1970: 1_700_000_000), features: first.values)
        try expect(profile.isValid, "profile is valid")
        let sameScore = try require(SpeakerFilter.score(features: first, profile: profile), "self score")
        try expect(sameScore > 0.99, "same features score near 1, got \(sameScore)")
        try expect(SpeakerFilter.matches(features: first, profile: profile), "same voice matches")
        let otherScore = try require(SpeakerFilter.score(features: other, profile: profile), "other score")
        try expect(otherScore < sameScore, "different voice scores lower")
        let badProfile = SpeakerProfile(features: [1, 2, 3])
        try expect(!badProfile.isValid, "wrong dimension is invalid")
        try expect(SpeakerFilter.score(features: first, profile: badProfile) == nil, "invalid profile has no score")
        try expect(!SpeakerFilter.matches(features: SpeakerFeatureVector(values: [0, 0]), profile: profile), "malformed features never match")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mac-voice-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SpeakerProfileStore(fileURL: root.appendingPathComponent("voice-profile.json"))
        try expect(store.load() == nil, "no profile initially")
        try expect(!store.exists(), "store does not exist initially")
        try store.save(profile)
        try expect(store.exists(), "profile file written")
        try expectEqual(store.load(), profile, "profile round-trips")
        let raw = try String(contentsOf: store.fileURL, encoding: .utf8)
        try expect(!raw.contains("samples"), "profile file has no raw sample array")
        try expect(raw.contains("features"), "profile file holds numeric features")
        do {
            try store.save(badProfile)
            throw CheckFailure("invalid profile should not save")
        } catch let error as SpeakerProfileError {
            try expectEqual(error, .invalidProfile, "invalid profile rejected")
        }
        try store.forget()
        try expect(!store.exists(), "forget removes the profile file")
        try store.forget()
        try expect(store.load() == nil, "forgetting twice is harmless")
    }

    // MARK: - Action feedback

    @MainActor
    private static func checkActionFeedback() async throws {
        let suite = "mac.voice.feedback.checks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CheckFailure("could not create defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let feedback = ActionFeedback(defaults: defaults)
        try expect(!feedback.isEnabled, "action feedback is off by default")
        defaults.set(true, forKey: VoicePreferenceKey.actionFeedback)
        try expect(feedback.isEnabled, "action feedback follows the stored preference")

        let expected: [(ActionFeedback.Kind, L10nKey)] = [
            (.completed, .feedbackCompleted),
            (.failed, .feedbackFailed),
            (.stopped, .feedbackStopped),
        ]
        for (kind, key) in expected {
            try expectEqual(ActionFeedback.spokenTextKey(for: kind), key, "fixed key for \(kind)")
            for language in AppLanguage.allCases {
                let text = L10n.translation(for: key, language: language)
                try expect(!text.isEmpty, "\(language.rawValue).\(key.rawValue) is nonempty")
            }
        }
    }

    // MARK: - Transcript routing and localized settings

    @MainActor
    private static func checkTranscriptRouting() async throws {
        let partial = VoiceTranscriptEvent(
            utteranceID: "u-1",
            revision: 1,
            kind: .partial,
            text: "open the",
            stablePrefix: ""
        )
        let final = VoiceTranscriptEvent(
            utteranceID: "u-1",
            revision: 2,
            kind: .final,
            text: "open the notes",
            stablePrefix: "open the notes"
        )
        let partialMessage = VoiceRouting.partialMessage(for: partial)
        try expectEqual(partialMessage["type"] as? String, "user.partial", "partial type")
        try expectEqual(partialMessage["text"] as? String, "open the", "partial text")
        try expectEqual(partialMessage["utterance_id"] as? String, "u-1", "utterance id")
        try expectEqual(partialMessage["revision"] as? Int, 1, "revision")
        try expectEqual(partialMessage["stable_prefix"] as? String, "", "stable prefix")
        try expectEqual(partialMessage["final"] as? Bool, false, "partial boundary flag")

        let finalMessage = VoiceRouting.finalMessage(for: final)
        try expectEqual(finalMessage["type"] as? String, "user.final", "final type")
        try expectEqual(finalMessage["text"] as? String, "open the notes", "final text")
        try expectEqual(finalMessage["source"] as? String, "voice", "voice source")
        try expectEqual(finalMessage["utterance_id"] as? String, "u-1", "final utterance id")
        try expectEqual(finalMessage["revision"] as? Int, 2, "final revision")
        try expectEqual(finalMessage["stable_prefix"] as? String, "open the notes", "final stable prefix")
        try expectEqual(finalMessage["final"] as? Bool, true, "final boundary flag")

        var gate = VoiceTranscriptGate()
        try expect(gate.accepts(partial), "first partial accepted")
        try expect(!gate.accepts(partial), "same revision rejected")
        try expect(gate.accepts(final), "final accepted")
        try expect(!gate.accepts(final), "duplicate final rejected")
        try expect(!gate.accepts(partial), "stale partial after final rejected")
        let next = VoiceTranscriptEvent(utteranceID: "u-2", revision: 1, kind: .final, text: "next", stablePrefix: "next")
        try expect(gate.accepts(next), "new utterance accepted")
        gate.reset()
        try expect(gate.accepts(final), "reset clears final history")

        for key in [
            L10nKey.voiceSectionListening, .voiceRequireWakePhrase, .voiceIgnoreSideConversation,
            .voiceMicrophone, .voiceEngineAutomatic, .voiceEngineStatusLoaded,
            .voiceEngineStatusActive, .voiceSectionSpeakerFilter, .voiceSpeakerFilterEnable,
            .voiceSpeakerProfilePrivacy, .voiceEngineReasonPackRuntimeMissing,
        ] {
            for language in AppLanguage.allCases {
                let text = L10n.translation(for: key, language: language)
                try expect(!text.isEmpty, "\(language.rawValue).\(key.rawValue) is translated")
            }
        }
    }

    // MARK: - Helpers

    private static func sine(frequency: Double, amplitude: Float, count: Int) -> [Float] {
        var samples = [Float](repeating: 0, count: count)
        let twoPi = 2 * Double.pi
        for index in 0..<count {
            samples[index] = amplitude * Float(sin(twoPi * frequency * Double(index) / 16_000))
        }
        return samples
    }
}
