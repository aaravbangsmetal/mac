import Foundation

/// Estimates how much of the microphone signal is speaker playback leaking
/// back into the mic.
///
/// The model is a single scalar leak factor: `echo = leak * playback`. The
/// leak adapts toward the observed mic/playback ratio when the mic is no
/// louder than playback. A mic that is clearly louder than playback is
/// near-end speech, so it never raises the leak estimate. Downward
/// adaptation is deliberately slow: a brief quiet mic frame must not erase a
/// learned echo path and let the next echo frame trigger barge-in.
public struct AdaptiveEchoEstimator: Sendable, Equatable {
    /// Learned leakage factor in 0...1.
    public private(set) var leak: Float
    /// Step size for upward adaptation (0...1).
    public var adaptationRate: Float
    /// Upper bound for the learned leak.
    public var maxLeak: Float

    public init(leak: Float = 0.3, adaptationRate: Float = 0.35, maxLeak: Float = 0.9) {
        let ceiling = Self.unit(maxLeak)
        self.leak = min(Self.unit(leak), ceiling)
        self.adaptationRate = Self.unit(adaptationRate)
        self.maxLeak = ceiling
    }

    /// Expected echo level at the microphone for a playback level, in 0...1.
    public func estimate(playbackLevel: Float) -> Float {
        Self.unit(leak * Self.unit(playbackLevel))
    }

    /// Learns from one mic/playback observation. Playback below 0.02 is too
    /// quiet to measure a ratio from and is ignored.
    public mutating func update(micLevel: Float, playbackLevel: Float) {
        let playback = Self.unit(playbackLevel)
        let mic = Self.unit(micLevel)
        guard playback >= 0.02 else { return }

        let ratio = mic / playback
        // Louder than playback means the user is talking over the audio;
        // treating that as echo would permanently block barge-in.
        guard ratio <= 1 else { return }

        let target = min(maxLeak, ratio)
        let rate = target > leak ? adaptationRate : adaptationRate * 0.05
        leak = Self.unit(leak + rate * (target - leak))
        if leak > maxLeak { leak = maxLeak }
    }

    private static func unit(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}

/// Separates the assistant's own voice (speaker playback) from the user's.
///
/// Playback level is tracked with an exponential decay (250 ms by default)
/// so a burst of TTS output keeps the guard closed while it rings out.
/// Barge-in is allowed only when nothing is playing back, or when the mic is
/// clearly above both the floor and the estimated echo.
public struct EchoGuard: Sendable {
    public var decayMs: Double
    public var playbackGate: Float
    public private(set) var estimator: AdaptiveEchoEstimator

    /// Peak playback level recorded at `lastPlaybackMs`; the current level is
    /// this value decayed to the query time.
    private var peakPlayback: Float = 0
    private var lastPlaybackMs: Double?

    public init(
        decayMs: Double = 250,
        playbackGate: Float = 0.01,
        estimator: AdaptiveEchoEstimator = AdaptiveEchoEstimator()
    ) {
        self.decayMs = decayMs
        self.playbackGate = playbackGate
        self.estimator = estimator
    }

    /// Playback level at `nowMs`, decayed from the last recorded peak.
    public func playbackLevel(at nowMs: Double) -> Float {
        guard let last = lastPlaybackMs else { return 0 }
        let elapsed = max(0, nowMs - last)
        let tau = max(1, decayMs)
        return peakPlayback * Float(exp(-elapsed / tau))
    }

    public func isPlayingBack(at nowMs: Double) -> Bool {
        playbackLevel(at: nowMs) > playbackGate
    }

    /// Records speaker output. The new peak is the larger of the decayed
    /// level and the new sample, so sparse level callbacks stay smooth.
    public mutating func notePlayback(level: Float, at nowMs: Double) {
        let incoming = Self.unit(level)
        let decayed = playbackLevel(at: nowMs)
        peakPlayback = max(decayed, incoming)
        // Out-of-order timestamps must not move the decay origin backwards.
        lastPlaybackMs = max(lastPlaybackMs ?? nowMs, nowMs)
    }

    /// Whether a mic level is strong enough to be the user barging in.
    ///
    /// With nothing playing back this is always allowed (the caller decides
    /// whether speech actually started). During playback the mic must exceed
    /// `max(floor, margin * estimator.estimate(playback))`.
    public func bargeInAllowed(
        micLevel: Float,
        nowMs: Double,
        margin: Float = 1.5,
        floor: Float = 0.085
    ) -> Bool {
        let playback = playbackLevel(at: nowMs)
        guard playback > playbackGate else { return true }
        let mic = Self.unit(micLevel)
        let echo = estimator.estimate(playbackLevel: playback)
        let threshold = max(floor, margin * echo)
        return mic > threshold
    }

    /// Notes the latest playback level and lets the estimator learn from the
    /// pair. Playback decay keeps running because the new peak is at least
    /// the decayed level.
    public mutating func observe(micLevel: Float, playbackLevel: Float, nowMs: Double) {
        notePlayback(level: playbackLevel, at: nowMs)
        let playback = self.playbackLevel(at: nowMs)
        estimator.update(micLevel: micLevel, playbackLevel: playback)
    }

    /// Clears playback tracking. The learned leak factor is kept because the
    /// room and speaker path have not changed.
    public mutating func reset() {
        peakPlayback = 0
        lastPlaybackMs = nil
    }

    private static func unit(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}
