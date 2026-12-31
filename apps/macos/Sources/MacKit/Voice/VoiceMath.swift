import Foundation

/// Pure audio math used by the microphone meter. Kept free of AVFoundation so
/// it can be checked deterministically.
public enum VoiceMath {
    /// Root mean square of `samples`. Empty input is silence.
    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples {
            sum += sample * sample
        }
        let mean = sum / Float(samples.count)
        guard mean.isFinite, mean > 0 else { return 0 }
        return mean.squareRoot()
    }

    /// Maps RMS amplitude to a 0...1 meter level.
    ///
    /// -50 dBFS and below reads as 0; full scale reads as 1. The curve is
    /// logarithmic so quiet speech still moves the meter.
    public static func level(fromRMS value: Float) -> Float {
        guard value.isFinite, value > 0 else { return 0 }
        let decibels = 20 * log10f(value)
        let floorDecibels: Float = -50
        let normalized = (decibels - floorDecibels) / -floorDecibels
        return min(max(normalized, 0), 1)
    }
}
