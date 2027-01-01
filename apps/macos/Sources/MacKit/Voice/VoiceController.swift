import AVFoundation
import Foundation
import Observation
import Speech

public enum VoicePhase: String, Sendable, Equatable, CaseIterable {
    case idle
    case requesting
    case listening
    case unavailable
}

/// Microphone capture, speech recognition and optional spoken replies.
///
/// Only the app side of voice lives here: the engine receives transcript text
/// through `onFinal`/`user.final` and decides what to do. Transcript events
/// carry an utterance ID, revision, stable prefix and final boundary through
/// `onTranscript`; transcript text is handed to callbacks and never logged;
/// `lastError` and `lastBackendIssue` carry stable codes only.
@MainActor
@Observable
public final class VoiceController {
    public static let shared = VoiceController()

    public var onPartial: ((String) -> Void)?
    public var onSteer: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?
    public var onTranscript: ((VoiceTranscriptEvent) -> Void)?
    public var onCommand: ((InstantCommand) -> Void)?
    public var onStopListening: (() -> Void)?
    public var onWake: (() -> Void)?
    public var onBargeIn: (() -> Void)?
    public var onLevel: ((Float) -> Void)?
    public var onFailure: ((String) -> Void)?

    /// Optional provider of visible on-screen text (titles/OCR). When set, a
    /// small set of misheard words is corrected to visible spellings. Nil is a
    /// no-op; the text is never stored or logged.
    public var visibleTextProvider: (() -> String?)?

    public private(set) var phase: VoicePhase = .idle
    public private(set) var isListening = false
    public var lastError: String?
    /// Separate status of installed, compatible, loaded and active speech
    /// backends, plus the latest reason a fallback happened.
    public private(set) var backendStatus = SpeechBackendStatus()
    /// Reason the last backend could not start or was swapped out.
    public private(set) var lastBackendIssue: SpeechBackendReason?
    /// True when the selected microphone could not be opened and the system
    /// default input was used instead.
    public private(set) var audioDeviceFallback = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let installer: SpeechModelInstaller
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var backend: StreamingSpeechBackend?
    @ObservationIgnored private var flow: VoiceFlowController?
    @ObservationIgnored private var router: SpeechBackendRouter?
    @ObservationIgnored private var activeBackendKind: SpeechEngineKind?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()

    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pipeline = 0
    @ObservationIgnored private var restartAttempts = 0
    @ObservationIgnored private var lastLevelEmitMs: Double = 0
    @ObservationIgnored private var playbackTask: Task<Void, Never>?
    @ObservationIgnored private var backendFinishing = false
    @ObservationIgnored private var didFallbackFromPack = false
    @ObservationIgnored private var appliedInputDeviceUID = ""

    private static let maximumRestartAttempts = 5
    private static let restartDelay: Duration = .milliseconds(300)
    private static let levelIntervalMs: Double = 50
    private static let playbackLevel: Float = 0.6
    private static let playbackTick: Duration = .milliseconds(50)

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.installer = SpeechModelInstaller()
    }

    // MARK: Permission

    /// Asks for Speech Recognition and Microphone access. Sets the phase to
    /// `unavailable` with `permission_denied` when either is refused.
    @discardableResult
    public func requestPermissions() async -> Bool {
        let speech = await Self.speechPermission()
        let microphone = await Self.microphonePermission()
        guard speech == .granted, microphone == .granted else {
            phase = .unavailable
            lastError = "permission_denied"
            return false
        }
        return true
    }

    /// Pure permission outcome: missing microphone always blocks; missing
    /// Speech permission blocks only when the Apple backend needs it.
    public nonisolated static func permissionErrorCode(
        microphoneGranted: Bool,
        speechGranted: Bool,
        speechRequired: Bool
    ) -> String? {
        if !microphoneGranted { return "permission_denied" }
        if speechRequired && !speechGranted { return "permission_denied" }
        return nil
    }

    // MARK: Listening

    /// Starts a listening session. Returns immediately; permission prompts and
    /// audio setup happen in a task so the caller never blocks the main thread.
    public func start() {
        guard !isListening, phase != .requesting else { return }
        generation += 1
        let token = generation
        lastError = nil
        lastBackendIssue = nil
        didFallbackFromPack = false
        restartAttempts = 0
        phase = .requesting
        Task { @MainActor [weak self] in
            await self?.prepareAndStartSession(token: token)
        }
    }

    /// Stops listening, stops any spoken reply and releases the microphone.
    /// Safe to call at any time.
    public func stop() {
        stopSpeaking()
        endSession(error: nil, newPhase: .idle)
    }

    /// Applies listening preference changes while a session is open. Changing
    /// the microphone restarts capture once; the in-progress utterance is
    /// discarded so a device swap cannot duplicate a final.
    public func preferencesDidChange() {
        let preferences = VoicePreferences(defaults: defaults)
        if isListening, let flow {
            flow.configure(
                alwaysListening: !preferences.requiresWake,
                ignoresSideConversation: preferences.ignoreSideConversation
            )
        }
        if preferences.inputDeviceUID != appliedInputDeviceUID {
            audioDevicePreferenceChanged()
        }
    }

    /// Restarts the current capture pipeline with the selected input device
    /// when the preference changed.
    public func audioDevicePreferenceChanged() {
        guard isListening, phase == .listening else { return }
        teardownAudio()
        let token = generation
        Task { @MainActor [weak self] in
            await self?.prepareAndStartSession(token: token)
        }
    }

    /// Builds the router the listening session uses from persisted
    /// preferences. Kept on the controller so checks can verify the production
    /// preference key and selection without opening the microphone.
    public static func makeBackendRouter(
        preferences: VoicePreferences,
        installer: SpeechModelInstaller,
        localeIdentifier: String,
        appleOnDeviceAvailable: Bool
    ) -> SpeechBackendRouter {
        SpeechBackendRouter(
            installer: installer,
            preference: preferences.speechEngine,
            locale: localeIdentifier,
            appleOnDeviceAvailable: appleOnDeviceAvailable
        )
    }

    private func prepareAndStartSession(token: Int) async {
        let preferences = VoicePreferences(defaults: defaults)
        let language = storedLanguage()
        let localeID = Self.recognizerLocale(for: language).identifier
        let appleAvailable = AppleSpeechBackend.appleOnDeviceAvailable(localeIdentifier: localeID)
        let router = Self.makeBackendRouter(
            preferences: preferences,
            installer: installer,
            localeIdentifier: localeID,
            appleOnDeviceAvailable: appleAvailable
        )
        self.router = router
        let selection = router.select()
        backendStatus = router.status()
        if selection.reason != nil || !didFallbackFromPack {
            lastBackendIssue = selection.reason
        }

        guard let selectionKind = selection.backend else {
            let code = selection.reason?.errorCode ?? SpeechBackendErrorCode.recognizerUnavailable.rawValue
            endSession(error: code, newPhase: .unavailable)
            return
        }
        if selectionKind == .modelPack, didFallbackFromPack {
            let code = (selection.reason ?? .unavailable).errorCode
            endSession(error: code, newPhase: .unavailable)
            return
        }

        let microphoneGranted = await Self.requestMicrophoneIfNeeded() == .granted
        guard token == generation else { return }
        let speechRequired = selectionKind == .appleOnDevice
        let speechGranted = speechRequired ? (await Self.requestSpeechIfNeeded() == .granted) : true
        guard token == generation else { return }

        if let errorCode = Self.permissionErrorCode(
            microphoneGranted: microphoneGranted,
            speechGranted: speechGranted,
            speechRequired: speechRequired
        ) {
            endSession(error: errorCode, newPhase: .unavailable)
            return
        }

        let backend: StreamingSpeechBackend
        switch selectionKind {
        case .appleOnDevice:
            backend = AppleSpeechBackend(locale: localeID)
        case .modelPack:
            guard let pack = selection.pack else {
                endSession(error: SpeechBackendErrorCode.packUnavailable.rawValue, newPhase: .unavailable)
                return
            }
            backend = LocalPackSpeechBackend(pack: pack, packDirectory: installer.directory, locale: localeID)
        case .appleNetwork:
            endSession(error: SpeechBackendErrorCode.onDeviceUnsupported.rawValue, newPhase: .unavailable)
            return
        }

        activeBackendKind = selectionKind
        do {
            try startListeningPipeline(token: token, backend: backend, preferences: preferences)
            isListening = true
            phase = .listening
            lastError = nil
            restartAttempts = 0
            router.markActive(selectionKind)
            backendStatus = router.status()
        } catch {
            if let backendError = error as? VoiceSetupError, case .backend(let backendCode) = backendError {
                teardownAudio()
                let mapped = backendCode == SpeechBackendErrorCode.notAuthorized.rawValue
                    ? "permission_denied"
                    : backendCode
                if activeBackendKind == .modelPack,
                   preferences.speechEngine == .automatic,
                   AppleSpeechBackend.appleOnDeviceAvailable(localeIdentifier: localeID),
                   !didFallbackFromPack {
                    didFallbackFromPack = true
                    let reason = SpeechBackendReason(rawValue: backendCode) ?? .packRuntimeMissing
                    lastBackendIssue = reason
                    router.noteReason(reason)
                    phase = .requesting
                    onLevel?(0)
                    Task { @MainActor [weak self] in
                        await self?.prepareAndStartSession(token: token)
                    }
                    return
                }
                endSession(error: mapped, newPhase: .unavailable)
                return
            }
            teardownAudio()
            endSession(error: Self.errorCode(for: error), newPhase: .unavailable)
        }
    }

    private func startListeningPipeline(
        token: Int,
        backend: StreamingSpeechBackend,
        preferences: VoicePreferences
    ) throws {
        let engine = AVAudioEngine()
        appliedInputDeviceUID = preferences.inputDeviceUID
        let deviceApplied = AudioInputDevices.apply(uid: preferences.inputDeviceUID, to: engine)
        audioDeviceFallback = !deviceApplied && !preferences.inputDeviceUID.isEmpty
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceSetupError.audioUnavailable
        }
        let sampleRate = format.sampleRate

        pipeline += 1
        let pipelineID = pipeline
        self.backend = backend
        backendFinishing = false

        let flow = VoiceFlowController(
            vadConfig: VADConfig(sampleRate: sampleRate),
            alwaysListening: !preferences.requiresWake,
            ignoresSideConversation: preferences.ignoreSideConversation
        )
        flow.textCorrector = { [weak self] text in
            self?.applyVisibleCorrection(to: text) ?? text
        }
        flow.onPartial = { [weak self] text in self?.onPartial?(text) }
        flow.onSteer = { [weak self] text in self?.onSteer?(text) }
        flow.onFinal = { [weak self] text in self?.onFinal?(text) }
        flow.onTranscript = { [weak self] event in self?.onTranscript?(event) }
        flow.onCommand = { [weak self] command in self?.handleFlowCommand(command) }
        flow.onWake = { [weak self] in self?.onWake?() }
        flow.onBargeIn = { [weak self] in self?.handleBargeIn() }
        flow.onStopSpeaking = { [weak self] in self?.stopSpeaking() }
        flow.onEndpointCommit = { [weak self] in self?.finishBackendForEndpoint() }
        self.flow = flow

        do {
            try backend.start(
                locale: backend.locale,
                onPartial: { [weak self] text in
                    guard let self, token == self.generation, pipelineID == self.pipeline, self.isListening else { return }
                    self.restartAttempts = 0
                    self.flow?.processPartial(text, at: Self.uptimeMs())
                },
                onFinal: { [weak self] text in
                    guard let self, token == self.generation, pipelineID == self.pipeline, self.isListening else { return }
                    self.restartAttempts = 0
                    self.backendFinishing = false
                    self.flow?.processFinal(text)
                    guard token == self.generation, pipelineID == self.pipeline, self.isListening else { return }
                    // Continuous listening: a finished recognition task cannot
                    // be reused, so start a fresh one while the session stays open.
                    self.scheduleRestart(token: token)
                },
                onError: { [weak self] code in
                    guard let self, token == self.generation, pipelineID == self.pipeline, self.isListening else { return }
                    self.backendFinishing = false
                    self.handleBackendFailure(code: code, token: token)
                }
            )
        } catch let error as SpeechBackendError {
            throw VoiceSetupError.backend(error.code)
        } catch {
            throw VoiceSetupError.backend(SpeechBackendErrorCode.recognitionFailed.rawValue)
        }

        // AVAudioEngine invokes a tap block on its realtime messenger queue.
        // Register it through a nonisolated helper so the block is not
        // main-actor isolated and can safely hop back with a Task.
        let tapHandler: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            let samples = VoiceController.samples(from: buffer)
            let timeMs = VoiceController.uptimeMs()
            Task { @MainActor [weak self] in
                guard let self, token == self.generation, pipelineID == self.pipeline, self.isListening else { return }
                self.backend?.append(samples: samples, sampleRate: sampleRate)
                self.handleAudio(samples, sampleRate: sampleRate, at: timeMs, token: token, pipelineID: pipelineID)
            }
        }
        Self.installTap(on: engine, format: format, handler: tapHandler)

        audioEngine = engine
        tapInstalled = true
        lastLevelEmitMs = 0

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw VoiceSetupError.audioUnavailable
        }
    }

    private func finishBackendForEndpoint() {
        guard let backend, !backendFinishing else { return }
        backendFinishing = true
        backend.finish()
    }

    private func handleFlowCommand(_ command: InstantCommand) {
        if command == .stopListening, let onStopListening {
            onStopListening()
        } else {
            onCommand?(command)
        }
    }

    private func applyVisibleCorrection(to text: String) -> String {
        guard let visible = visibleTextProvider?(), !visible.isEmpty else { return text }
        return VisibleNameCorrector.correct(text: text, visibleText: visible)
    }

    private func handleAudio(
        _ samples: [Float],
        sampleRate: Double,
        at timeMs: Double,
        token: Int,
        pipelineID: Int
    ) {
        guard token == generation, pipelineID == pipeline, isListening, let flow else { return }
        flow.processAudio(samples: samples, sampleRate: sampleRate, at: timeMs)
        guard timeMs - lastLevelEmitMs >= Self.levelIntervalMs else { return }
        lastLevelEmitMs = timeMs
        onLevel?(flow.currentLevel)
    }

    private func handleBackendFailure(code: String, token: Int) {
        guard token == generation, isListening else { return }

        let speechRequired = activeBackendKind == .appleOnDevice
        let micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speechAuthorized = !speechRequired || SFSpeechRecognizer.authorizationStatus() == .authorized
        if Self.permissionErrorCode(
            microphoneGranted: micAuthorized,
            speechGranted: speechAuthorized,
            speechRequired: speechRequired
        ) != nil {
            endSession(error: "permission_denied", newPhase: .unavailable)
            return
        }
        if code == SpeechBackendErrorCode.notAuthorized.rawValue
            || code == SpeechBackendErrorCode.onDeviceUnsupported.rawValue
            || code == SpeechBackendErrorCode.recognizerUnavailable.rawValue {
            endSession(error: code, newPhase: .unavailable)
            return
        }

        // A local pack that fails at runtime returns to Apple on-device when
        // the preference is Automatic and Apple is available, with a visible
        // reason; it never loops back to the broken pack.
        if activeBackendKind == .modelPack,
           VoicePreferences(defaults: defaults).speechEngine == .automatic,
           AppleSpeechBackend.appleOnDeviceAvailable(
               localeIdentifier: Self.recognizerLocale(for: storedLanguage()).identifier
           ),
           !didFallbackFromPack {
            didFallbackFromPack = true
            let reason = SpeechBackendReason(rawValue: code) ?? .packRuntimeMissing
            lastBackendIssue = reason
            router?.noteReason(reason)
            teardownAudio()
            phase = .listening
            onLevel?(0)
            Task { @MainActor [weak self] in
                await self?.prepareAndStartSession(token: token)
            }
            return
        }

        restartAttempts += 1
        let normalized = SpeechBackendErrorCode(rawValue: code)?.rawValue ?? SpeechBackendErrorCode.recognitionFailed.rawValue
        guard restartAttempts <= Self.maximumRestartAttempts else {
            endSession(error: normalized, newPhase: .unavailable)
            return
        }
        scheduleRestart(token: token)
    }

    private func handleBargeIn() {
        stopSpeaking()
        onBargeIn?()
    }

    private func scheduleRestart(token: Int) {
        teardownAudio()
        onLevel?(0)
        phase = .listening
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.restartDelay)
            guard let self, token == self.generation, self.isListening else { return }
            await self.prepareAndStartSession(token: token)
        }
    }

    private func endSession(error: String?, newPhase: VoicePhase) {
        generation += 1
        teardownAudio()
        isListening = false
        phase = newPhase
        lastError = error
        restartAttempts = 0
        lastLevelEmitMs = 0
        backendFinishing = false
        didFallbackFromPack = false
        router?.markActive(nil)
        if let router {
            backendStatus = router.status()
        }
        onLevel?(0)
        if let error {
            onFailure?(error)
        }
    }

    private func teardownAudio() {
        pipeline += 1
        if let engine = audioEngine {
            engine.stop()
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
            }
        }
        tapInstalled = false
        audioEngine = nil
        backend?.cancel()
        backend = nil
        flow = nil
    }

    // MARK: Speech output

    /// Reads `text` aloud with the configured language. The shell calls this
    /// only when the user enabled Speak answers.
    public func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        stopSpeaking()
        let utterance = AVSpeechUtterance(string: trimmed)
        if let voice = Self.voice(for: storedLanguage()) {
            utterance.voice = voice
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
        startPlaybackTracking()
    }

    /// Resolves a language code such as `en` to an installed system voice.
    private static func voice(for language: String) -> AVSpeechSynthesisVoice? {
        let lowered = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else {
            return AVSpeechSynthesisVoice(language: "en-US")
        }
        if let exact = AVSpeechSynthesisVoice(language: lowered) {
            return exact
        }
        let match = AVSpeechSynthesisVoice.speechVoices().first { voice in
            let identifier = voice.language.lowercased()
            return identifier == lowered
                || identifier.hasPrefix(lowered + "-")
                || identifier.hasPrefix(lowered + "_")
        }
        return match ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    public func stopSpeaking() {
        playbackTask?.cancel()
        playbackTask = nil
        _ = synthesizer.stopSpeaking(at: .immediate)
    }

    public var isSpeaking: Bool {
        synthesizer.isSpeaking
    }

    /// Keeps the echo guard aware that speaker output is playing so the
    /// microphone does not mistake it for the user and trigger barge-in.
    /// The task ends on its own once the synthesizer finishes speaking.
    private func startPlaybackTracking() {
        playbackTask?.cancel()
        flow?.notePlayback(level: Self.playbackLevel, at: Self.uptimeMs())
        playbackTask = Task { @MainActor [weak self] in
            var startupTicksRemaining = 20
            while !Task.isCancelled {
                guard let self else { return }
                if self.synthesizer.isSpeaking {
                    startupTicksRemaining = 0
                    self.flow?.notePlayback(level: Self.playbackLevel, at: Self.uptimeMs())
                } else if startupTicksRemaining <= 0 {
                    return
                } else {
                    startupTicksRemaining -= 1
                }
                do {
                    try await Task.sleep(for: Self.playbackTick)
                } catch {
                    return
                }
            }
        }
    }

    // MARK: Recognition helpers

    private func storedLanguage() -> String {
        let value = defaults.string(forKey: SettingsDefaultsKey.language) ?? "en"
        return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "en" : value
    }

    /// Whether Apple on-device recognition supports `language`. Reads system
    /// capabilities only and never prompts.
    public nonisolated static func appleOnDeviceAvailable(language: String) -> Bool {
        AppleSpeechBackend.appleOnDeviceAvailable(localeIdentifier: recognizerLocale(for: language).identifier)
    }

    /// Whether on-device speech recognition supports `language`.
    public nonisolated static func isLanguageSupported(_ language: String) -> Bool {
        let lowered = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        return SFSpeechRecognizer.supportedLocales().contains { locale in
            let identifier = locale.identifier.lowercased()
            return identifier == lowered
                || identifier.hasPrefix(lowered + "-")
                || identifier.hasPrefix(lowered + "_")
        }
    }

    /// Resolves a language code such as `en` to a locale the speech framework
    /// supports. Prefers the US region when available, then the first matching
    /// region, then English.
    public nonisolated static func recognizerLocale(for language: String) -> Locale {
        let supported = SFSpeechRecognizer.supportedLocales()
        let lowered = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = supported.first(where: { $0.identifier.lowercased() == lowered }) {
            return exact
        }
        let matches = supported.filter { locale in
            let identifier = locale.identifier.lowercased()
            return identifier.hasPrefix(lowered + "-") || identifier.hasPrefix(lowered + "_")
        }
        if let us = matches.first(where: { $0.identifier.lowercased() == lowered + "-us" }) {
            return us
        }
        if let first = matches.sorted(by: { $0.identifier < $1.identifier }).first {
            return first
        }
        if let fallback = supported.first(where: { $0.identifier.lowercased() == "en-us" }) {
            return fallback
        }
        return Locale(identifier: "en-US")
    }

    // MARK: Audio helpers

    private nonisolated static func uptimeMs() -> Double {
        ProcessInfo.processInfo.systemUptime * 1_000
    }

    private nonisolated static func samples(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channels = buffer.floatChannelData else { return [] }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: channels[0], count: frameCount))
    }

    private static func errorCode(for error: Error) -> String {
        if let setup = error as? VoiceSetupError {
            switch setup {
            case .audioUnavailable: return "audio_unavailable"
            case .backend(let code): return code
            }
        }
        return "recognition_failed"
    }

    private enum VoiceSetupError: Error {
        case audioUnavailable
        case backend(String)
    }

    private enum PermissionOutcome: Sendable {
        case granted
        case notGranted
    }

    private nonisolated static func permissionOutcome(
        for status: SFSpeechRecognizerAuthorizationStatus
    ) -> PermissionOutcome {
        status == .authorized ? .granted : .notGranted
    }

    private static func speechPermission() async -> PermissionOutcome {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else {
            return Self.permissionOutcome(for: current)
        }
        let status = await requestSpeechAuthorizationStatus()
        return Self.permissionOutcome(for: status)
    }

    private static func requestSpeechIfNeeded() async -> PermissionOutcome {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return .granted }
        if status != .notDetermined { return .notGranted }
        return await speechPermission()
    }

    private static func microphonePermission() async -> PermissionOutcome {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return .granted }
        if status != .notDetermined { return .notGranted }
        let granted = await requestMicrophoneAccess()
        return granted ? .granted : .notGranted
    }

    private static func requestMicrophoneIfNeeded() async -> PermissionOutcome {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return .granted }
        if status != .notDetermined { return .notGranted }
        return await microphonePermission()
    }
}


// Permission prompts invoke their completion on a TCC callback queue. Forming
// those closures in a nonisolated free function avoids inheriting the main
// actor isolation of the caller, which would trap at runtime when TCC replies.
private func requestSpeechAuthorizationStatus() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
        SFSpeechRecognizer.requestAuthorization { status in
            continuation.resume(returning: status)
        }
    }
}

private func requestMicrophoneAccess() async -> Bool {
    await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            continuation.resume(returning: granted)
        }
    }
}


// AVAudioNode installTap accepts a non-Sendable block, so a closure literal
// written inside the main actor would inherit main-actor isolation and trap
// when the audio thread calls it. Passing a @Sendable handler through a
// nonisolated function keeps the registered block free of actor isolation.
private extension VoiceController {
    nonisolated static func installTap(
        on engine: AVAudioEngine,
        format: AVAudioFormat,
        handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            handler(buffer)
        }
    }
}
