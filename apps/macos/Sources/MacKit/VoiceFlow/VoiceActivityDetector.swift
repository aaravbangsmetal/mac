import Foundation

/// Tuning for ``VoiceActivityDetector``.
///
/// Frames passed to the detector are expected to be mono Float samples at
/// `sampleRate`. If the capture pipeline runs at another rate, set
/// `sampleRate` to the capture rate so frame durations and the zero-crossing
/// bounds stay accurate.
public struct VADConfig: Sendable, Equatable {
    public var sampleRate: Double
    public var frameMs: Double
    public var threshold: Float
    public var minSpeechMs: Double
    public var minSilenceMs: Double
    public var noiseAdaptRate: Float

    public init(
        sampleRate: Double = 16000,
        frameMs: Double = 20,
        threshold: Float = 0.02,
        minSpeechMs: Double = 200,
        minSilenceMs: Double = 500,
        noiseAdaptRate: Float = 0.02
    ) {
        self.sampleRate = sampleRate
        self.frameMs = frameMs
        self.threshold = threshold
        self.minSpeechMs = minSpeechMs
        self.minSilenceMs = minSilenceMs
        self.noiseAdaptRate = noiseAdaptRate
    }
}

public enum VADEvent: Equatable, Sendable {
    case none
    case speechStarted
    case speechEnded
}

/// A small energy + zero-crossing voice activity detector with an adaptive
/// noise floor. It is a pure value type: one detector per audio stream.
///
/// Voiced frames need enough RMS energy to clear the adaptive threshold and a
/// zero-crossing rate inside the range where speech lives. The lower bound
/// rejects DC and mains hum; the upper bound rejects broadband hiss.
public struct VoiceActivityDetector: Sendable {
    public static let minVoiceHz: Double = 80
    public static let maxVoiceHz: Double = 3600

    public let config: VADConfig

    /// Exponentially averaged RMS of recent quiet frames (never updated by
    /// voiced speech).
    public private(set) var noiseFloor: Float = 0
    public private(set) var isSpeaking: Bool = false

    private var voicedMs: Double = 0
    private var silenceMs: Double = 0

    public init(config: VADConfig = VADConfig()) {
        self.config = config
    }

    /// RMS a frame must reach to count as voiced. The fixed threshold is the
    /// minimum; steady background noise raises it so a noisy room is not
    /// mistaken for speech.
    public var speechThreshold: Float {
        max(max(0, config.threshold), noiseFloor * 2)
    }

    /// Minimum and maximum zero-crossing rate for voiced audio at the
    /// configured sample rate.
    public var zeroCrossingBounds: ClosedRange<Double> {
        let rate = max(1, config.sampleRate)
        let lower = (2 * Self.minVoiceHz / rate)
        let upper = min(0.95, 2 * Self.maxVoiceHz / rate)
        return lower...max(lower, upper)
    }

    /// Processes one frame of mono samples.
    ///
    /// Returns `.speechStarted` on the frame where voiced audio first reaches
    /// `minSpeechMs` and `.speechEnded` once unvoiced audio has lasted
    /// `minSilenceMs` continuously. Short blips never start speech, and short
    /// gaps never end it.
    public mutating func process(frame: [Float], at timeMs: Double) -> VADEvent {
        _ = timeMs
        guard !frame.isEmpty else { return .none }

        let sampleRate = max(1, config.sampleRate)
        let frameDurationMs = Double(frame.count) / sampleRate * 1000
        let rms = AudioMath.rms(frame)
        let zcr = Self.zeroCrossingRate(frame)
        let threshold = speechThreshold
        let voiced = rms >= threshold && zeroCrossingBounds.contains(zcr)

        if voiced {
            silenceMs = 0
            if isSpeaking {
                voicedMs += frameDurationMs
                return .none
            }
            voicedMs += frameDurationMs
            if voicedMs >= max(0, config.minSpeechMs) {
                isSpeaking = true
                silenceMs = 0
                return .speechStarted
            }
            return .none
        }

        // Unvoiced frame.
        if isSpeaking {
            silenceMs += frameDurationMs
            if silenceMs >= max(0, config.minSilenceMs) {
                isSpeaking = false
                voicedMs = 0
                silenceMs = 0
                return .speechEnded
            }
            return .none
        }

        // A voiced blip that never reached minSpeechMs is discarded on the
        // first unvoiced frame instead of accumulating across bursts.
        voicedMs = 0

        // Only genuine quiet frames (below even the fixed floor) may teach the
        // noise floor; a rejected click or tone above the floor must not.
        if rms < threshold {
            let rate = Float(min(max(config.noiseAdaptRate, 0), 1))
            noiseFloor = max(0, noiseFloor + rate * (rms - noiseFloor))
        }
        return .none
    }

    public mutating func reset() {
        noiseFloor = 0
        isSpeaking = false
        voicedMs = 0
        silenceMs = 0
    }

    /// Sign changes per sample boundary. Pure tones give about `2 f / rate`.
    static func zeroCrossingRate(_ frame: [Float]) -> Double {
        guard frame.count > 1 else { return 0 }
        var crossings = 0
        var previous = frame[0]
        for index in 1..<frame.count {
            let current = frame[index]
            if (previous >= 0) != (current >= 0) {
                crossings += 1
            }
            previous = current
        }
        return Double(crossings) / Double(frame.count - 1)
    }
}
