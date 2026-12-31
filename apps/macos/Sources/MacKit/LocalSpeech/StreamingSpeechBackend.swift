import Foundation

/// Stable error codes produced by streaming speech backends. They are
/// identifiers only and never contain audio or transcript text.
public enum SpeechBackendErrorCode: String, Equatable, Sendable, CaseIterable {
    case notAuthorized = "not_authorized"
    case recognizerUnavailable = "recognizer_unavailable"
    case onDeviceUnsupported = "on_device_unsupported"
    case noSpeech = "no_speech"
    case recognitionFailed = "recognition_failed"
    case finalTimeout = "final_timeout"
    case packUnavailable = "pack_unavailable"
    case packRuntimeMissing = "pack_runtime_missing"
    case packRuntimeNotExecutable = "pack_runtime_not_executable"
    case packUnsupportedProtocol = "pack_unsupported_protocol"
    case packInvalidSampleRate = "pack_invalid_sample_rate"
    case runnerFailed = "runner_failed"
    case runnerTimeout = "runner_timeout"
    case invalidOutput = "invalid_output"
}

/// Error thrown when a backend cannot start. Carries a stable code only.
public struct SpeechBackendError: Error, Equatable, Sendable {
    public let code: String

    public init(code: String) {
        self.code = code
    }

    public static func == (lhs: SpeechBackendError, rhs: SpeechBackendError) -> Bool {
        lhs.code == rhs.code
    }
}

/// One streaming speech-to-text backend: Apple's on-device recognizer or an
/// installed local model pack runner.
///
/// The voice layer owns microphone capture; a backend only consumes mono
/// float samples and reports partial text, one final text, or a stable error
/// code. Implementations never log audio or transcripts.
@MainActor
public protocol StreamingSpeechBackend: AnyObject {
    /// Preferred input sample rate for the backend, in Hz.
    var sampleRate: Double { get }
    /// Locale identifier the backend was created for.
    var locale: String { get }

    /// Begins a recognition stream. Throws `SpeechBackendError` with a stable
    /// code when the backend cannot start.
    func start(
        locale: String,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) throws

    /// Streams mono float samples in -1...1 at `sampleRate`.
    func append(samples: [Float], sampleRate: Double)

    /// Signals end of audio and asks the backend for its final transcript.
    func finish()

    /// Stops immediately. No callbacks fire after this returns.
    func cancel()
}
