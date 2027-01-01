import AVFoundation
import Foundation

public enum MicrophoneCaptureError: Error, Equatable, Sendable {
    case noInputDevice
    case failedToStart
}

/// Owns a minimal `AVAudioEngine` input tap for the voice layer.
///
/// It does not request microphone permission (the voice layer does that through
/// `AVCaptureDevice`) and it never logs audio. Buffers and the rounded RMS level
/// are delivered on the main actor. Call `stop()` before releasing the object.
@MainActor
public final class MicrophoneCapture {
    /// Called on the main actor for every captured buffer.
    public var onBuffer: ((AVAudioPCMBuffer, AVAudioFormat) -> Void)?

    /// Latest RMS level in 0...1, updated on the main actor per buffer.
    public private(set) var level: Float = 0

    /// True while the engine is running.
    public private(set) var isRunning: Bool = false

    private let engine = AVAudioEngine()
    private var tapInstalled = false

    public init() {}

    /// Installs a tap on the input node and starts the engine. Throws
    /// `MicrophoneCaptureError.noInputDevice` when there is no usable input
    /// format, or `.failedToStart` when the engine refuses to start.
    public func start() throws {
        guard !isRunning else { return }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw MicrophoneCaptureError.noInputDevice
        }

        let boxedFormat = FormatBox(format)
        // The tap block is called on a realtime audio thread; register it
        // through a nonisolated helper so it is not main-actor isolated.
        let tapHandler: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            // The tap runs on a realtime audio thread and hands us a timestamp
            // instead of the format, so pair the buffer with the tap format.
            let captured = CapturedBuffer(buffer: buffer, format: boxedFormat.format)
            let measuredLevel = MicrophoneCapture.rmsLevel(of: buffer)
            Task { @MainActor [weak self] in
                self?.handleTap(captured, level: measuredLevel)
            }
        }
        Self.installTap(on: input, format: format, handler: tapHandler)
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            tapInstalled = false
            throw MicrophoneCaptureError.failedToStart
        }
        isRunning = true
    }

    /// Removes the tap and stops the engine. Safe to call when not running.
    public func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        isRunning = false
        level = 0
    }

    private func handleTap(_ captured: CapturedBuffer, level measured: Float) {
        guard isRunning else { return }
        level = measured
        onBuffer?(captured.buffer, captured.format)
    }

    /// Computed in place on the audio thread so no sample array is allocated there.
    private nonisolated static func rmsLevel(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        let channel = channels[0]
        var sum: Double = 0
        for index in 0..<count {
            let value = Double(channel[index])
            sum += value * value
        }
        let mean = sum / Double(count)
        guard mean.isFinite, mean > 0 else { return 0 }
        let value = Float(mean.squareRoot())
        return min(max(value.isFinite ? value : 0, 0), 1)
    }
}

/// Boxes non-Sendable AVFoundation objects for the hop from the audio thread to
/// the main actor. The buffer is only read on the main actor after the hop.
private struct CapturedBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let format: AVAudioFormat
}

private struct FormatBox: @unchecked Sendable {
    let format: AVAudioFormat

    init(_ format: AVAudioFormat) {
        self.format = format
    }
}


private extension MicrophoneCapture {
    nonisolated static func installTap(
        on input: AVAudioInputNode,
        format: AVAudioFormat,
        handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            handler(buffer)
        }
    }
}
