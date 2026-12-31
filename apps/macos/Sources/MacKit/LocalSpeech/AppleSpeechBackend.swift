import AVFoundation
import Foundation
import Speech

/// Streaming backend backed by Apple's on-device `SFSpeechRecognizer`.
///
/// It wraps `OnDeviceSpeechRecognizer`, which already owns the recognition
/// request, finalisation timeout and error-code mapping. Audio stays on the
/// Mac because the wrapped recognizer always requires on-device recognition.
@MainActor
public final class AppleSpeechBackend: StreamingSpeechBackend {
    public let sampleRate: Double = SpeechAudio.targetSampleRate
    public private(set) var locale: String

    private let recognizer: OnDeviceSpeechRecognizer

    public init(locale: String = "en-US", recognizer: OnDeviceSpeechRecognizer = OnDeviceSpeechRecognizer()) {
        self.locale = locale
        self.recognizer = recognizer
    }

    /// Whether Apple's on-device recognizer supports `localeIdentifier`.
    /// Reads framework capabilities only; never prompts for permission.
    public nonisolated static func appleOnDeviceAvailable(localeIdentifier: String) -> Bool {
        guard !localeIdentifier.isEmpty else { return false }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) else {
            return false
        }
        return recognizer.supportsOnDeviceRecognition
    }

    public func start(
        locale: String,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) throws {
        self.locale = locale
        let authorization = recognizer.refreshAuthorization()
        guard authorization == .authorized else {
            throw SpeechBackendError(code: SpeechBackendErrorCode.notAuthorized.rawValue)
        }
        guard recognizer.prepare(localeIdentifier: locale) else {
            throw SpeechBackendError(code: SpeechBackendErrorCode.onDeviceUnsupported.rawValue)
        }
        recognizer.start(
            localeIdentifier: locale,
            onPartial: onPartial,
            onFinal: onFinal,
            onError: onError
        )
    }

    public func append(samples: [Float], sampleRate: Double) {
        guard let buffer = Self.makeBuffer(samples: samples, sampleRate: sampleRate) else { return }
        recognizer.append(buffer: buffer)
    }

    public func finish() {
        recognizer.finishAudio()
    }

    public func cancel() {
        recognizer.stop()
    }

    /// Converts mono float samples into the `AVAudioPCMBuffer` the wrapped
    /// recognizer consumes. Returns nil for empty or invalid input.
    nonisolated static func makeBuffer(samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 0 else { return nil }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            return nil
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channels = buffer.floatChannelData else { return nil }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channels[0].update(from: base, count: samples.count)
            }
        }
        return buffer
    }
}
