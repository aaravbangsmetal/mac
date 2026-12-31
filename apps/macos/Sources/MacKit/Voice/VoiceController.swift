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
/// through `onFinal`/`user.final` and decides what to do. Transcript text is
/// handed to callbacks and never logged; `lastError` carries stable codes only.
@MainActor
@Observable
public final class VoiceController {
    public static let shared = VoiceController()

    public var onPartial: ((String) -> Void)?
    public var onSteer: ((String) -> Void)?
    public var onFinal: ((String) -> Void)?
    public var onCommand: ((InstantCommand) -> Void)?
    public var onWake: (() -> Void)?
    public var onBargeIn: (() -> Void)?
    public var onLevel: ((Float) -> Void)?
    public var onFailure: ((String) -> Void)?

    public private(set) var phase: VoicePhase = .idle
    public private(set) var isListening = false
    public var lastError: String?

    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var flow: VoiceFlowController?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()

    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pipeline = 0
    @ObservationIgnored private var restartAttempts = 0
    @ObservationIgnored private var lastLevelEmitMs: Double = 0
    @ObservationIgnored private var playbackTask: Task<Void, Never>?

    private static let maximumRestartAttempts = 5
    private static let restartDelay: Duration = .milliseconds(300)
    private static let levelIntervalMs: Double = 50
    private static let playbackLevel: Float = 0.6
    private static let playbackTick: Duration = .milliseconds(50)

    public init() {}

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

    // MARK: Listening

    /// Starts a listening session. Returns immediately; permission prompts and
    /// audio setup happen in a task so the caller never blocks the main thread.
    public func start() {
        guard !isListening, phase != .requesting else { return }
        generation += 1
        let token = generation
        lastError = nil
        phase = .requesting
        Task { @MainActor [weak self] in
            await self?.beginSession(token: token)
        }
    }

    /// Stops listening, stops any spoken reply and releases the microphone.
    /// Safe to call at any time.
    public func stop() {
        stopSpeaking()
        endSession(error: nil, newPhase: .idle)
    }

    private func beginSession(token: Int) async {
        let authorized = await requestPermissions()
        guard token == generation else {
            // stop() raced the permission prompts.
            if !isListening, phase == .unavailable {
                phase = .idle
                lastError = nil
            }
            return
        }
        guard authorized else {
            onFailure?("permission_denied")
            return
        }
        recognizer = makeRecognizer()
        startListeningPipeline(token: token)
    }

    private func startListeningPipeline(token: Int) {
        guard let recognizer else {
            endSession(error: SpeechRecognitionErrorCode.recognizerUnavailable.rawValue, newPhase: .unavailable)
            return
        }
        // Live voice has no network opt-in or model-pack inference route.
        let speechEngine = SpeechEnginePolicy.choose(
            policy: SpeechEnginePolicy(locale: recognizer.locale.identifier),
            requestedOnDeviceOnly: true,
            hasModelPack: false,
            appleOnDeviceAvailable: recognizer.supportsOnDeviceRecognition
        )
        guard speechEngine == .appleOnDevice else {
            endSession(error: SpeechRecognitionErrorCode.onDeviceUnsupported.rawValue, newPhase: .unavailable)
            return
        }
        guard recognizer.isAvailable else {
            endSession(error: SpeechRecognitionErrorCode.recognizerUnavailable.rawValue, newPhase: .unavailable)
            return
        }
        do {
            try startRecognitionPipeline(recognizer: recognizer, token: token)
            isListening = true
            phase = .listening
            lastError = nil
        } catch {
            endSession(error: "audio_unavailable", newPhase: .unavailable)
        }
    }

    private func startRecognitionPipeline(recognizer: SFSpeechRecognizer, token: Int) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceSetupError.audioUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = true

        pipeline += 1
        let pipelineID = pipeline

        let sampleRate = format.sampleRate
        let flow = VoiceFlowController(
            vadConfig: VADConfig(sampleRate: sampleRate),
            transcriptMode: .engineRouted
        )
        flow.onPartial = { [weak self] text in self?.onPartial?(text) }
        flow.onSteer = { [weak self] text in self?.onSteer?(text) }
        flow.onFinal = { [weak self] text in self?.onFinal?(text) }
        flow.onCommand = { [weak self] command in self?.onCommand?(command) }
        flow.onWake = { [weak self] in self?.onWake?() }
        flow.onBargeIn = { [weak self] in self?.handleBargeIn() }
        self.flow = flow

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            let samples = Self.samples(from: buffer)
            let timeMs = Self.uptimeMs()
            Task { @MainActor [weak self] in
                self?.handleAudio(samples, sampleRate: sampleRate, at: timeMs, token: token, pipelineID: pipelineID)
            }
        }

        audioEngine = engine
        self.request = request
        tapInstalled = true
        lastLevelEmitMs = 0

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw VoiceSetupError.audioUnavailable
        }
        startRecognitionTask(with: request, recognizer: recognizer, token: token, pipelineID: pipelineID)
    }

    private func startRecognitionTask(
        with request: SFSpeechAudioBufferRecognitionRequest,
        recognizer: SFSpeechRecognizer,
        token: Int,
        pipelineID: Int
    ) {
        task?.cancel()
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let isFinal = result?.isFinal ?? false
            let hasResult = result != nil
            let failure = Self.failureKind(for: error)
            Task { @MainActor [weak self] in
                self?.handleRecognition(
                    text: text,
                    isFinal: isFinal,
                    hasResult: hasResult,
                    failure: failure,
                    token: token,
                    pipelineID: pipelineID
                )
            }
        }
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

    private func handleRecognition(
        text: String,
        isFinal: Bool,
        hasResult: Bool,
        failure: RecognitionFailure,
        token: Int,
        pipelineID: Int
    ) {
        guard token == generation, pipelineID == pipeline, isListening else { return }

        if hasResult, !text.isEmpty, !isFinal {
            restartAttempts = 0
            flow?.processPartial(text, at: Self.uptimeMs())
        }

        if isFinal {
            restartAttempts = 0
            flow?.processFinal(text)
            guard token == generation, pipelineID == pipeline, isListening else { return }
            // Continuous listening: a finalized task cannot be reused, so
            // start a fresh one while the session stays open.
            scheduleRestart(token: token)
            return
        }

        guard failure != .none, failure != .cancelled else { return }

        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized
            || SFSpeechRecognizer.authorizationStatus() != .authorized {
            endSession(error: "permission_denied", newPhase: .unavailable)
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            endSession(error: "recognizer_unavailable", newPhase: .unavailable)
            return
        }

        restartAttempts += 1
        guard restartAttempts <= Self.maximumRestartAttempts else {
            endSession(error: "recognition_failed", newPhase: .unavailable)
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
            self.startListeningPipeline(token: token)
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
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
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
        if let voice = Self.voice(for: SettingsStore.shared.language) {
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

    // MARK: Recognition setup

    private func makeRecognizer() -> SFSpeechRecognizer? {
        let locale = Self.recognizerLocale(for: SettingsStore.shared.language)
        if let recognizer = SFSpeechRecognizer(locale: locale) {
            return recognizer
        }
        return SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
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

    private nonisolated static func failureKind(for error: (any Error)?) -> RecognitionFailure {
        guard let error else { return .none }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSUserCancelledError {
            return .cancelled
        }
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return .cancelled
        }
        if nsError.domain == "kAFAssistantErrorDomain", nsError.code == 216 {
            return .cancelled
        }
        return .other
    }

    private enum RecognitionFailure: Sendable {
        case none
        case cancelled
        case other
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
        return await withCheckedContinuation { (continuation: CheckedContinuation<PermissionOutcome, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: Self.permissionOutcome(for: status))
            }
        }
    }

    private static func microphonePermission() async -> PermissionOutcome {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return .granted }
        if status != .notDetermined { return .notGranted }
        let granted: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
        return granted ? .granted : .notGranted
    }

    private enum VoiceSetupError: Error {
        case audioUnavailable
    }
}
