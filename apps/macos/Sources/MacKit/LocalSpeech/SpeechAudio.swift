import Foundation

/// Pure audio helpers shared by microphone capture, VAD-friendly chunking and tests.
///
/// Everything here works on mono 32-bit float samples in the range -1...1 and
/// never touches hardware, so it can run on any thread and in checks.
public enum SpeechAudio {
    /// The sample rate used by the speech pipeline and the chunker.
    public static let targetSampleRate: Double = 16000
    /// One chunker frame is 20 ms, the usual window for energy-based VAD.
    public static let defaultFrameMilliseconds: Int = 20
    /// Sample count of a 20 ms frame at 16 kHz (320 samples).
    public static let defaultFrameSamples: Int = 320

    /// Linear-interpolation resampler. The output length is `samples.count * to / from`
    /// rounded to the nearest sample. Positions past the final input sample are
    /// clamped to the final sample so upsampling never invents extra energy.
    public static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double = targetSampleRate) -> [Float] {
        guard !samples.isEmpty else { return [] }
        guard sourceRate.isFinite, targetRate.isFinite, sourceRate > 0, targetRate > 0 else { return [] }
        if sourceRate == targetRate { return samples }

        let outputCount = Int((Double(samples.count) * targetRate / sourceRate).rounded())
        guard outputCount > 0 else { return [] }

        let step = sourceRate / targetRate
        let lastIndex = samples.count - 1
        var output = [Float]()
        output.reserveCapacity(outputCount)
        for index in 0..<outputCount {
            let position = Double(index) * step
            let lower = Int(position)
            if lower >= lastIndex {
                output.append(samples[lastIndex])
                continue
            }
            let fraction = Float(position - Double(lower))
            let a = samples[lower]
            let b = samples[lower + 1]
            output.append(a + (b - a) * fraction)
        }
        return output
    }

    /// Root-mean-square level of the samples. Returns 0 for an empty buffer.
    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
        }
        let mean = sum / Double(samples.count)
        guard mean.isFinite, mean > 0 else { return 0 }
        return Float(mean.squareRoot())
    }

    /// Converts float samples to signed 16-bit PCM, clamping outside -1...1.
    public static func toInt16(_ samples: [Float]) -> [Int16] {
        var output = [Int16]()
        output.reserveCapacity(samples.count)
        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            let clamped = min(max(finite, -1), 1)
            output.append(Int16((clamped * 32767.0).rounded()))
        }
        return output
    }

    /// Builds a 16-bit PCM mono WAV file: a 44-byte canonical header followed by
    /// little-endian samples. The sample rate is clamped to a valid 32-bit value.
    public static func wavData(samples: [Float], sampleRate: Double) -> Data {
        let pcm = toInt16(samples)
        let rate: UInt32
        if sampleRate.isFinite, sampleRate > 0 {
            rate = UInt32(clamping: Int64(sampleRate.rounded()))
        } else {
            rate = UInt32(targetSampleRate)
        }
        let dataSize = UInt32(clamping: pcm.count * MemoryLayout<Int16>.size)
        let riffSize = UInt32(clamping: 36 + pcm.count * MemoryLayout<Int16>.size)
        let byteRate = UInt32(clamping: UInt64(rate) * 2)

        var data = Data()
        data.reserveCapacity(44 + pcm.count * MemoryLayout<Int16>.size)
        data.append(contentsOf: Array("RIFF".utf8))
        appendUInt32(riffSize, to: &data)
        data.append(contentsOf: Array("WAVE".utf8))

        data.append(contentsOf: Array("fmt ".utf8))
        appendUInt32(16, to: &data)
        appendUInt16(1, to: &data)
        appendUInt16(1, to: &data)
        appendUInt32(rate, to: &data)
        appendUInt32(byteRate, to: &data)
        appendUInt16(2, to: &data)
        appendUInt16(16, to: &data)

        data.append(contentsOf: Array("data".utf8))
        appendUInt32(dataSize, to: &data)
        for sample in pcm {
            let bits = UInt16(bitPattern: sample).littleEndian
            withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        let little = value.littleEndian
        withUnsafeBytes(of: little) { data.append(contentsOf: $0) }
    }

    /// Signed 16-bit little-endian PCM bytes, one channel, for streamed stdin.
    public static func pcm16Data(_ samples: [Float]) -> Data {
        let ints = toInt16(samples)
        var data = Data(capacity: ints.count * MemoryLayout<Int16>.size)
        for sample in ints {
            let bits = UInt16(bitPattern: sample).littleEndian
            withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        let little = value.littleEndian
        withUnsafeBytes(of: little) { data.append(contentsOf: $0) }
    }
}

/// Accumulates arbitrary-sized buffers and emits fixed 20 ms frames at 16 kHz,
/// so a VAD can score whole frames regardless of how the audio device chunks it.
///
/// Pure value type with no I/O. `flush()` returns whatever is left (shorter than
/// one frame) and resets the pending tail.
public struct AudioChunker: Sendable, Equatable {
    public let frameSamples: Int
    private var pending: [Float] = []

    public init(frameSamples: Int = SpeechAudio.defaultFrameSamples) {
        self.frameSamples = max(1, frameSamples)
    }

    /// Number of samples waiting for the next complete frame.
    public var pendingSampleCount: Int { pending.count }

    /// Seconds covered by one frame at 16 kHz.
    public var frameDuration: TimeInterval {
        Double(frameSamples) / SpeechAudio.targetSampleRate
    }

    /// Adds samples and returns every complete frame that became available.
    @discardableResult
    public mutating func append(_ samples: [Float]) -> [[Float]] {
        guard !samples.isEmpty else { return [] }
        pending.append(contentsOf: samples)
        guard pending.count >= frameSamples else { return [] }
        var frames = [[Float]]()
        frames.reserveCapacity(pending.count / frameSamples)
        var offset = 0
        while pending.count - offset >= frameSamples {
            frames.append(Array(pending[offset..<(offset + frameSamples)]))
            offset += frameSamples
        }
        if offset > 0 {
            pending.removeFirst(offset)
        }
        return frames
    }

    /// Returns the partial frame left over and clears the buffer.
    public mutating func flush() -> [Float] {
        let tail = pending
        pending.removeAll(keepingCapacity: false)
        return tail
    }
}


/// Keeps a bounded tail of recent audio so a local streaming runner can be
/// started on the first speech frame without clipping the beginning of a word.
///
/// Pure value type; used on the audio queue by ``LocalPackSpeechBackend``.
public struct AudioPreRollBuffer: Sendable, Equatable {
    public let maxSamples: Int
    private var tail: [Float] = []

    public init(maxSamples: Int) {
        self.maxSamples = max(0, maxSamples)
    }

    public var count: Int { tail.count }

    /// Appends samples and keeps only the newest `maxSamples`.
    public mutating func append(_ samples: [Float]) {
        guard maxSamples > 0, !samples.isEmpty else { return }
        tail.append(contentsOf: samples)
        if tail.count > maxSamples {
            tail.removeFirst(tail.count - maxSamples)
        }
    }

    /// Returns the buffered samples and clears the buffer.
    public mutating func drain() -> [Float] {
        defer { tail.removeAll(keepingCapacity: false) }
        return tail
    }

    public mutating func reset() {
        tail.removeAll(keepingCapacity: false)
    }
}
