import Foundation

/// Pure audio math shared by the meter, VAD and echo guard.
public enum AudioMath {
    /// RMS at or below this level maps to 0 on the normalized scale.
    public static let floorDecibels: Float = -60

    /// Root-mean-square of the samples, ignoring non-finite values.
    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples {
            guard sample.isFinite else { continue }
            let value = Double(sample)
            sum += value * value
        }
        let mean = sum / Double(samples.count)
        return Float((max(0, mean)).squareRoot())
    }

    /// Maps RMS to 0...1 on a decibel scale: `floorDecibels` (default -60 dB)
    /// is 0 and full scale (0 dB) is 1. A linear RMS scale would leave normal
    /// speech squashed into the bottom fifth of a level meter.
    public static func normalized(rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        let db = 20 * log10(Double(rms))
        let range = Double(-floorDecibels)
        guard range > 0 else { return rms >= 1 ? 1 : 0 }
        let value = 1 + db / range
        return Float(min(max(value, 0), 1))
    }
}

/// A smoothed 0...1 display level with a fast attack and a slow release.
///
/// Audio callbacks arrive at uneven intervals; the meter takes the actual
/// time step so the ballistics stay the same at any buffer size.
public struct AudioLevelMeter: Sendable {
    public var attackMs: Double
    public var releaseMs: Double
    public private(set) var level: Float = 0
    private var lastPushMs: Double?

    public init(attackMs: Double = 40, releaseMs: Double = 160) {
        self.attackMs = attackMs
        self.releaseMs = releaseMs
    }

    /// Pushes one block's RMS and returns the smoothed 0...1 level.
    ///
    /// The first push initializes the meter to the block's level so the UI
    /// has something to show immediately; later pushes follow an exponential
    /// envelope with `attackMs` when rising and `releaseMs` when falling.
    @discardableResult
    public mutating func push(rms: Float, nowMs: Double) -> Float {
        let target = AudioMath.normalized(rms: rms)
        guard let last = lastPushMs else {
            lastPushMs = nowMs
            level = target
            return level
        }

        let dt = max(0, nowMs - last)
        lastPushMs = max(last, nowMs)
        guard dt > 0 else { return level }

        let tau = max(1, target >= level ? attackMs : releaseMs)
        let alpha = Float(1 - exp(-dt / tau))
        level += (target - level) * alpha
        if !level.isFinite { level = target }
        level = min(max(level, 0), 1)
        return level
    }

    public mutating func reset() {
        level = 0
        lastPushMs = nil
    }
}
