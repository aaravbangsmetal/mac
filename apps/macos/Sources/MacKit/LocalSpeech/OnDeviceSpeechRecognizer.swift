import AVFoundation
import Foundation
import Observation
import Speech

/// What the system reports about Speech support for a locale.
public struct OnDeviceSpeechCapabilities: Equatable, Sendable {
    public var supportedLocales: [String]
    public var supportsOnDevice: Bool

    public init(supportedLocales: [String], supportsOnDevice: Bool) {
        self.supportedLocales = supportedLocales
        self.supportsOnDevice = supportsOnDevice
    }
}

/// Stable codes passed to the recognizer's error callback. They are identifiers,
/// never transcripts or localized descriptions, so callers can log them safely.
public enum SpeechRecognitionErrorCode: String, Equatable, Sendable {
    case notAuthorized = "not_authorized"
    case recognizerUnavailable = "recognizer_unavailable"
    case onDeviceUnsupported = "on_device_unsupported"
    case noSpeech = "no_speech"
    case recognitionFailed = "recognition_failed"
    case finalTimeout = "final_timeout"
}

/// Speech permission state as the app presents it. `unavailable` covers anything
/// the system does not describe, including a missing on-device model.
public enum SpeechAuthorizationState: Equatable, Sendable {
    /// Mirror of the Speech framework's status, kept separate so the mapping can
    /// be checked without calling into the framework.
    public enum SystemStatus: Equatable, Sendable {
        case notDetermined
        case denied
        case restricted
        case authorized
    }

    case notDetermined
    case denied
    case restricted
    case authorized
    case unavailable

    /// Pure mapping used by `init(status:)` and by checks.
    public static func authorizationState(from status: SystemStatus) -> SpeechAuthorizationState {
        switch status {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorized: return .authorized
        }
    }

    public init(status: SFSpeechRecognizerAuthorizationStatus) {
        switch status {
        case .notDetermined:
            self = Self.authorizationState(from: SystemStatus.notDetermined)
        case .denied:
            self = Self.authorizationState(from: SystemStatus.denied)
        case .restricted:
            self = Self.authorizationState(from: SystemStatus.restricted)
        case .authorized:
            self = Self.authorizationState(from: SystemStatus.authorized)
        @unknown default:
            self = .unavailable
        }
    }
}

/// Wrapper around Apple's on-device `SFSpeechRecognizer`.
///
/// The recognizer never owns the microphone: the voice layer feeds it
/// `AVAudioPCMBuffer`s from its own `AVAudioEngine` and calls `finishAudio()`
/// when the user stops speaking. It never logs audio, partials, finals or
/// errors; callbacks carry the transcript and stable error codes only.
@MainActor
@Observable
public final class OnDeviceSpeechRecognizer {
    /// Latest known Speech permission state.
    public private(set) var authorization: SpeechAuthorizationState

    /// How long `finishAudio()` waits for Apple's final result before settling
    /// with the latest partial transcript (or a `final_timeout` error).
    public var finalTimeoutSeconds: TimeInterval = 3.0

    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var preparedLocale: String?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var onPartial: ((String) -> Void)?
    @ObservationIgnored private var onFinal: ((String) -> Void)?
    @ObservationIgnored private var onError: ((String) -> Void)?
    @ObservationIgnored private var latestTranscript = ""
    @ObservationIgnored private var terminalDelivered = false
    @ObservationIgnored private var didSignalEndOfAudio = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var finalTimeoutTask: Task<Void, Never>?

    public init() {
        authorization = SpeechAuthorizationState(status: SFSpeechRecognizer.authorizationStatus())
    }

    /// True between a successful `start` and the terminal callback or `stop()`.
    public var isListening: Bool {
        task != nil && !terminalDelivered
    }

    // MARK: - Authorization and capabilities

    @discardableResult
    public func refreshAuthorization() -> SpeechAuthorizationState {
        let state = SpeechAuthorizationState(status: SFSpeechRecognizer.authorizationStatus())
        authorization = state
        return state
    }

    /// Asks the system for Speech permission. The system decides whether a
    /// prompt is shown; when a decision already exists this returns immediately.
    public func requestAuthorization() async -> SpeechAuthorizationState {
        let status = await requestSpeechAuthorizationStatus()
        let state = SpeechAuthorizationState(status: status)
        authorization = state
        return state
    }

    /// System locales plus whether on-device recognition is supported for
    /// `localeIdentifier`. Reads from the framework; never prompts.
    public func capabilities(localeIdentifier: String) -> OnDeviceSpeechCapabilities {
        let locales = SFSpeechRecognizer.supportedLocales().map(\.identifier).sorted()
        let supported = supportsOnDevice(localeIdentifier: localeIdentifier)
        return OnDeviceSpeechCapabilities(supportedLocales: locales, supportsOnDevice: supported)
    }

    /// True when the framework has a recognizer for the locale and it can run
    /// without sending audio to a server. Does not check permission.
    public func supportsOnDevice(localeIdentifier: String) -> Bool {
        guard !localeIdentifier.isEmpty,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        else {
            return false
        }
        return recognizer.supportsOnDeviceRecognition
    }

    /// Resolves and caches the recognizer for `localeIdentifier`. Returns true
    /// when it exists and supports on-device recognition.
    @discardableResult
    public func prepare(localeIdentifier: String) -> Bool {
        guard !localeIdentifier.isEmpty,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              recognizer.supportsOnDeviceRecognition
        else {
            self.recognizer = nil
            self.preparedLocale = nil
            return false
        }
        self.recognizer = recognizer
        self.preparedLocale = localeIdentifier
        return true
    }

    // MARK: - Recognition

    /// Starts a new on-device recognition task. Any previous task is cancelled
    /// silently first. Validation failures are reported through `onError` with
    /// a `SpeechRecognitionErrorCode` raw value.
    public func start(
        localeIdentifier: String,
        onPartial: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) {
        let state = refreshAuthorization()
        teardownActive()

        guard state == .authorized else {
            onError(SpeechRecognitionErrorCode.notAuthorized.rawValue)
            return
        }
        let cachedRecognizer = preparedLocale == localeIdentifier ? self.recognizer : nil
        guard !localeIdentifier.isEmpty,
              let recognizer = cachedRecognizer ?? SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
        else {
            onError(SpeechRecognitionErrorCode.recognizerUnavailable.rawValue)
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            onError(SpeechRecognitionErrorCode.onDeviceUnsupported.rawValue)
            return
        }

        generation &+= 1
        let activeGeneration = generation
        self.recognizer = recognizer
        self.preparedLocale = localeIdentifier
        self.latestTranscript = ""
        self.terminalDelivered = false
        self.didSignalEndOfAudio = false
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        self.request = request

        let task = startRecognitionTask(recognizer: recognizer, request: request) { [weak self] text, isFinal, errorCode in
            Task { @MainActor [weak self] in
                self?.handleCallback(text: text, isFinal: isFinal, errorCode: errorCode, generation: activeGeneration)
            }
        }
        self.task = task
    }

    /// Feeds captured audio to the active request. Buffers arriving after the
    /// task finished are ignored.
    public func append(buffer: AVAudioPCMBuffer) {
        guard !terminalDelivered, !didSignalEndOfAudio, let request else { return }
        request.append(buffer)
    }

    /// Signals end of audio and waits up to `finalTimeoutSeconds` for Apple's
    /// final result. If none arrives, the latest partial becomes the final
    /// transcript, or `final_timeout` is reported when nothing was heard.
    public func finishAudio() {
        guard let request, !terminalDelivered, !didSignalEndOfAudio else { return }
        didSignalEndOfAudio = true
        request.endAudio()
        finalTimeoutTask?.cancel()
        let timeout = max(0.05, finalTimeoutSeconds)
        let activeGeneration = generation
        finalTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.handleFinalTimeout(generation: activeGeneration)
        }
    }

    /// Cancels any active task silently. Safe to call repeatedly; no callbacks
    /// fire after this returns.
    public func stop() {
        teardownActive()
        terminalDelivered = true
        didSignalEndOfAudio = false
        latestTranscript = ""
    }

    // MARK: - Private

    private func handleCallback(text: String, isFinal: Bool, errorCode: String?, generation: Int) {
        guard generation == self.generation, !terminalDelivered else { return }

        if let errorCode {
            // Ending audio or silence can surface an error after partials were
            // already recognized; prefer the last partial over losing the words.
            if !latestTranscript.isEmpty {
                finish(with: latestTranscript)
            } else {
                fail(code: errorCode)
            }
            return
        }

        if !text.isEmpty {
            latestTranscript = text
        }

        if isFinal {
            if !text.isEmpty {
                finish(with: text)
            } else if !latestTranscript.isEmpty {
                finish(with: latestTranscript)
            } else {
                fail(code: SpeechRecognitionErrorCode.noSpeech.rawValue)
            }
            return
        }

        if !text.isEmpty {
            onPartial?(text)
        }
    }

    private func handleFinalTimeout(generation: Int) {
        guard generation == self.generation, !terminalDelivered else { return }
        finalTimeoutTask = nil
        if latestTranscript.isEmpty {
            fail(code: SpeechRecognitionErrorCode.finalTimeout.rawValue)
        } else {
            finish(with: latestTranscript)
        }
    }

    private func finish(with text: String) {
        guard !terminalDelivered else { return }
        terminalDelivered = true
        let handler = onFinal
        teardownActive()
        handler?(text)
    }

    private func fail(code: String) {
        guard !terminalDelivered else { return }
        terminalDelivered = true
        let handler = onError
        teardownActive()
        handler?(code)
    }

    /// Invalidates queued callbacks, cancels the task and timeout, and drops
    /// references and handler closures. Does not fire any callback.
    private func teardownActive() {
        generation &+= 1
        finalTimeoutTask?.cancel()
        finalTimeoutTask = nil
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        onPartial = nil
        onFinal = nil
        onError = nil
    }
}


// Formed outside the main actor so the TCC callback queue can resume safely.
private func requestSpeechAuthorizationStatus() async -> SFSpeechRecognizerAuthorizationStatus {
    await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
        SFSpeechRecognizer.requestAuthorization { status in
            continuation.resume(returning: status)
        }
    }
}


// SFSpeechRecognizer calls its recognition handler on a framework queue; the
// closure is formed in this nonisolated helper so it never inherits main-actor
// isolation and traps when invoked off the main thread.
private func startRecognitionTask(
    recognizer: SFSpeechRecognizer,
    request: SFSpeechAudioBufferRecognitionRequest,
    handler: @escaping @Sendable (String, Bool, String?) -> Void
) -> SFSpeechRecognitionTask {
    recognizer.recognitionTask(with: request) { result, error in
        let text = result?.bestTranscription.formattedString ?? ""
        let isFinal = result?.isFinal ?? false
        let errorCode: String? = error == nil ? nil : SpeechRecognitionErrorCode.recognitionFailed.rawValue
        handler(text, isFinal, errorCode)
    }
}
