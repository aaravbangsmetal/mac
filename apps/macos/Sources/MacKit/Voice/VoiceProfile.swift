import AVFoundation
import Foundation
import Observation

/// Fixed-size numeric summary of a speaker's voice. Only these numbers are
/// stored; raw audio is never written to disk.
public struct SpeakerFeatureVector: Codable, Equatable, Sendable {
    public static let dimension = 12
    public var values: [Float]

    public init(values: [Float]) {
        self.values = values
    }

    public var isValid: Bool {
        values.count == Self.dimension && values.allSatisfy { $0.isFinite }
    }
}

/// Deterministic spectral and energy features used for the optional local
/// speaker preference filter.
///
/// Features are computed frame by frame from mono samples in -1...1 at
/// `sampleRate` and averaged over voiced frames. The math is pure so it can be
/// checked with synthetic tones without a microphone.
public enum SpeakerFeatureExtractor {
    public static let bandCount = 8

    public struct Options: Sendable, Equatable {
        public var frameMilliseconds: Double
        public var minimumRMS: Float

        public init(frameMilliseconds: Double = 20, minimumRMS: Float = 0.01) {
            self.frameMilliseconds = max(5, frameMilliseconds)
            self.minimumRMS = max(0, minimumRMS)
        }
    }

    /// Extracts one averaged feature vector, or nil when no voiced frame is
    /// present.
    public static func extract(
        samples: [Float],
        sampleRate: Double,
        options: Options = Options()
    ) -> SpeakerFeatureVector? {
        guard sampleRate.isFinite, sampleRate > 0, !samples.isEmpty else { return nil }
        let frameSize = max(16, Int((sampleRate * options.frameMilliseconds / 1000).rounded()))
        guard samples.count >= frameSize else { return nil }

        var sum = [Float](repeating: 0, count: SpeakerFeatureVector.dimension)
        var voicedFrames = 0
        var start = 0
        while start + frameSize <= samples.count {
            let frame = Array(samples[start..<(start + frameSize)])
            if let features = frameFeatures(
                frame,
                sampleRate: sampleRate,
                minimumRMS: options.minimumRMS
            ) {
                for index in 0..<SpeakerFeatureVector.dimension {
                    sum[index] += features[index]
                }
                voicedFrames += 1
            }
            start += frameSize
        }
        guard voicedFrames > 0 else { return nil }
        let mean = sum.map { $0 / Float(voicedFrames) }
        let vector = SpeakerFeatureVector(values: mean)
        return vector.isValid ? vector : nil
    }

    /// One 12-value frame vector: normalized log energy, zero-crossing rate,
    /// spectral centroid, spectral flatness and eight band energy ratios.
    static func frameFeatures(_ frame: [Float], sampleRate: Double, minimumRMS: Float) -> [Float]? {
        let rms = SpeechAudio.rms(frame)
        guard rms >= minimumRMS, rms > 0 else { return nil }

        let count = frame.count
        guard count > 1 else { return nil }
        let hannDenominator = Double(count - 1)
        let nyquist = max(1, sampleRate / 2)
        let highest = min(6_000, nyquist * 0.9)
        let lowest = min(100, highest * 0.5)
        let ratio: Double = highest > lowest && highest > 0 ? pow(highest / max(lowest, 1), 1 / Double(bandCount - 1)) : 1
        var centers = [Double](repeating: lowest, count: bandCount)
        for index in 0..<bandCount {
            centers[index] = min(nyquist, lowest * pow(ratio, Double(index)))
        }

        var energies = [Double](repeating: 0, count: bandCount)
        for band in 0..<bandCount {
            let omega = 2 * Double.pi * centers[band] / sampleRate
            var real = 0.0
            var imaginary = 0.0
            for (index, sample) in frame.enumerated() {
                let window = 0.5 * (1 - cos(2 * Double.pi * Double(index) / max(1, hannDenominator)))
                let value = Double(sample) * window
                let theta = omega * Double(index)
                real += value * cos(theta)
                imaginary -= value * sin(theta)
            }
            energies[band] = (real * real + imaginary * imaginary) / Double(count)
        }
        let total = energies.reduce(0, +)
        guard total.isFinite, total > 1e-12 else { return nil }

        let ratios = energies.map { Float($0 / total) }
        let centroid = energies.enumerated().reduce(0.0) { partial, item in
            partial + centers[item.offset] * item.element
        } / total
        let centroidNormalized = min(max(centroid / nyquist, 0), 1)
        let arithmetic = total / Double(bandCount)
        let epsilon = 1e-12
        let logSum = energies.reduce(0.0) { $0 + log($1 + epsilon) }
        let geometric = exp(logSum / Double(bandCount))
        let flatness = min(max(geometric / (arithmetic + epsilon), 0), 1)
        let zcr = zeroCrossingRate(frame)
        let decibels = 20 * log10(Double(rms))
        let logEnergy = min(max((decibels + 60) / 60, 0), 1)

        var vector: [Float] = [
            Float(logEnergy),
            Float(zcr),
            Float(centroidNormalized),
            Float(flatness),
        ]
        vector.append(contentsOf: ratios)
        guard vector.count == SpeakerFeatureVector.dimension, vector.allSatisfy({ $0.isFinite }) else {
            return nil
        }
        return vector
    }

    static func zeroCrossingRate(_ frame: [Float]) -> Double {
        guard frame.count > 1 else { return 0 }
        var crossings = 0
        for index in 1..<frame.count {
            if (frame[index - 1] >= 0) != (frame[index] >= 0) {
                crossings += 1
            }
        }
        return Double(crossings) / Double(frame.count - 1)
    }
}

/// Stored speaker profile. Contains only a numeric feature vector.
public struct SpeakerProfile: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var createdAt: Date
    public var features: [Float]

    public init(createdAt: Date = Date(), features: [Float], schemaVersion: Int = SpeakerProfile.currentSchemaVersion) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.features = features
    }

    public var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion
            && features.count == SpeakerFeatureVector.dimension
            && features.allSatisfy { $0.isFinite }
    }

    public var featureVector: SpeakerFeatureVector {
        SpeakerFeatureVector(values: features)
    }
}

/// Reads and writes the single local voice profile JSON file.
public struct SpeakerProfileStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = SpeakerProfileStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    /// `~/Library/Application Support/Mac/voice-profile.json`.
    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Mac", isDirectory: true)
            .appendingPathComponent("voice-profile.json", isDirectory: false)
    }

    public func load(fileManager: FileManager = .default) -> SpeakerProfile? {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let profile = try? JSONDecoder().decode(SpeakerProfile.self, from: data),
              profile.isValid
        else {
            return nil
        }
        return profile
    }

    public func save(_ profile: SpeakerProfile, fileManager: FileManager = .default) throws {
        guard profile.isValid else { throw SpeakerProfileError.invalidProfile }
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(profile)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw SpeakerProfileError.ioFailed
        }
    }

    public func forget(fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch {
            throw SpeakerProfileError.ioFailed
        }
    }

    public func exists(fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: fileURL.path)
    }
}

public enum SpeakerProfileError: Error, Equatable, Sendable {
    case invalidProfile
    case ioFailed
}

/// Scores whether incoming audio resembles the enrolled profile.
///
/// This is a convenience preference only. It is never permission to approve a
/// confirmation, run a tool, or weaken any safety rule.
public enum SpeakerFilter {
    public static let defaultThreshold: Float = 0.80

    /// Similarity in 0...1 (1 means the same feature direction). Nil when the
    /// vector or profile has the wrong shape.
    public static func score(features: SpeakerFeatureVector, profile: SpeakerProfile) -> Float? {
        guard features.isValid, profile.isValid else { return nil }
        let a = features.values.map { Double($0 - 0.5) }
        let b = profile.features.map { Double($0 - 0.5) }
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for index in 0..<a.count {
            dot += a[index] * b[index]
            normA += a[index] * a[index]
            normB += b[index] * b[index]
        }
        guard normA > 0, normB > 0 else { return 0 }
        let similarity = dot / (normA.squareRoot() * normB.squareRoot())
        let clamped = min(max(similarity, 0), 1)
        return Float(clamped)
    }

    public static func score(samples: [Float], sampleRate: Double, profile: SpeakerProfile) -> Float? {
        guard let features = SpeakerFeatureExtractor.extract(samples: samples, sampleRate: sampleRate) else {
            return nil
        }
        return score(features: features, profile: profile)
    }

    public static func matches(
        features: SpeakerFeatureVector,
        profile: SpeakerProfile,
        threshold: Float = SpeakerFilter.defaultThreshold
    ) -> Bool {
        guard let value = score(features: features, profile: profile) else { return false }
        return value >= min(max(threshold, 0), 1)
    }
}

/// Records a few seconds of microphone audio, extracts features in memory and
/// saves only the averaged numeric profile. Raw audio is discarded.
@MainActor
@Observable
public final class VoiceProfileEnroller {
    public private(set) var isRecording = false
    public private(set) var progress: Double = 0
    public private(set) var lastError: String?
    public private(set) var savedProfile: SpeakerProfile?

    private let capture = MicrophoneCapture()
    private let store: SpeakerProfileStore
    private let durationSeconds: Double
    private var collected: [Float] = []
    private var targetSampleCount = 0
    private var capturedRate: Double = 0
    private var isFinishing = false

    public init(store: SpeakerProfileStore = SpeakerProfileStore(), durationSeconds: Double = 3.0) {
        self.store = store
        self.durationSeconds = max(0.5, durationSeconds)
    }

    public var existingProfile: SpeakerProfile? {
        store.load()
    }

    public var profileExists: Bool {
        store.exists()
    }

    public func start() {
        guard !isRecording else { return }
        lastError = nil
        savedProfile = nil
        collected = []
        progress = 0
        capturedRate = 0
        targetSampleCount = 0
        isFinishing = false

        capture.onBuffer = { [weak self] buffer, format in
            self?.consume(buffer: buffer, format: format)
        }
        do {
            try capture.start()
            isRecording = true
        } catch {
            capture.onBuffer = nil
            isRecording = false
            lastError = "microphone_unavailable"
        }
    }

    public func cancel() {
        capture.stop()
        capture.onBuffer = nil
        collected = []
        isRecording = false
        isFinishing = false
        progress = 0
    }

    public func forget() {
        do {
            try store.forget()
            savedProfile = nil
            lastError = nil
        } catch {
            lastError = "profile_forget_failed"
        }
    }

    private func consume(buffer: AVAudioPCMBuffer, format: AVAudioFormat) {
        guard isRecording, !isFinishing else { return }
        guard let channels = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        if capturedRate <= 0 {
            capturedRate = format.sampleRate
            targetSampleCount = max(1, Int(format.sampleRate * durationSeconds))
        }
        collected.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: frameCount))
        progress = min(0.99, Double(collected.count) / Double(max(1, targetSampleCount)))
        if collected.count >= targetSampleCount {
            finish()
        }
    }

    private func finish() {
        guard isRecording, !isFinishing else { return }
        isFinishing = true
        capture.stop()
        capture.onBuffer = nil
        isRecording = false
        let samples = collected
        let rate = capturedRate
        collected = []
        progress = 1

        Task { @MainActor [weak self] in
            let features = await Task.detached(priority: .userInitiated) {
                SpeakerFeatureExtractor.extract(samples: samples, sampleRate: rate)
            }.value
            guard let self else { return }
            guard let features else {
                self.lastError = "no_voice_detected"
                self.isFinishing = false
                return
            }
            let profile = SpeakerProfile(features: features.values)
            do {
                try self.store.save(profile)
                self.savedProfile = profile
                self.lastError = nil
            } catch {
                self.lastError = "profile_save_failed"
            }
            self.isFinishing = false
        }
    }
}
