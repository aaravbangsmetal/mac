import Darwin
import Foundation

/// Streaming backend that runs an installed local model pack in a child
/// process and speaks a small JSON-lines protocol over pipes.
///
/// Input: single-channel signed 16-bit little-endian PCM at the pack's
/// `sample_rate` (default 16000). Output: one JSON object per line —
/// `{"type":"partial","text":"…"}`, `{"type":"final","text":"…"}` or
/// `{"type":"error","code":"…"}`.
///
/// Audio resampling and pipe writes happen on a private serial queue, never on
/// the main actor. The runner is killed on cancel, terminal output, timeout or
/// removal; audio and transcripts are never logged.
@MainActor
public final class LocalPackSpeechBackend: StreamingSpeechBackend {
    public struct Configuration: Sendable, Equatable {
        public var finishTimeoutSeconds: TimeInterval
        public var startupTimeoutSeconds: TimeInterval
        public var preRollMilliseconds: Double
        public var speechThreshold: Float
        public var maxOutputLineBytes: Int
        public var maxTranscriptCharacters: Int

        public init(
            finishTimeoutSeconds: TimeInterval = 3.0,
            startupTimeoutSeconds: TimeInterval = 5.0,
            preRollMilliseconds: Double = 300,
            speechThreshold: Float = 0.01,
            maxOutputLineBytes: Int = 64 * 1024,
            maxTranscriptCharacters: Int = 10_000
        ) {
            self.finishTimeoutSeconds = finishTimeoutSeconds
            self.startupTimeoutSeconds = startupTimeoutSeconds
            self.preRollMilliseconds = preRollMilliseconds
            self.speechThreshold = speechThreshold
            self.maxOutputLineBytes = maxOutputLineBytes
            self.maxTranscriptCharacters = maxTranscriptCharacters
        }
    }

    public let pack: SpeechModelPack
    public let packDirectory: URL
    public let configuration: Configuration
    public private(set) var locale: String
    public var sampleRate: Double { Double(pack.effectiveSampleRate) }

    private var onPartial: (@MainActor (String) -> Void)?
    private var onFinal: (@MainActor (String) -> Void)?
    private var onError: (@MainActor (String) -> Void)?

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var audioQueue = DispatchQueue(label: "Mac.SpeechPackAudio", qos: .userInitiated)
    private var pipeState = AudioPipeState()
    private var processExited = false
    private var stdoutClosed = false
    private var receivedOutput = false
    private var didRequestFinish = false
    private var terminalDelivered = false
    private var latestPartial = ""
    private var generation = 0
    private var startupTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var exitFallbackTask: Task<Void, Never>?

    public init(
        pack: SpeechModelPack,
        packDirectory: URL,
        configuration: Configuration = Configuration(),
        locale: String = "en-US"
    ) {
        self.pack = pack
        self.packDirectory = packDirectory
        self.configuration = configuration
        self.locale = pack.language ?? locale
    }

    // MARK: - StreamingSpeechBackend

    public func start(
        locale: String,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) throws {
        cancel()
        if let language = pack.language, !language.isEmpty {
            self.locale = language
        } else {
            self.locale = locale
        }

        if let issue = SpeechPackRuntime.issue(pack: pack, in: packDirectory) {
            throw SpeechBackendError(code: issue.errorCode)
        }
        guard let runnerURL = SpeechPackRuntime.runnerURL(for: pack, in: packDirectory) else {
            throw SpeechBackendError(code: SpeechBackendErrorCode.packRuntimeMissing.rawValue)
        }

        generation &+= 1
        let activeGeneration = generation
        terminalDelivered = false
        didRequestFinish = false
        receivedOutput = false
        processExited = false
        stdoutClosed = false
        latestPartial = ""
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        // A runner killed mid-write must fail the write, not raise SIGPIPE in
        // the app process.
        _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let process = Process()
        process.executableURL = runnerURL
        process.arguments = pack.runnerArgs ?? []
        process.currentDirectoryURL = packDirectory.appendingPathComponent(pack.id, isDirectory: true)
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["MAC_SPEECH_MODEL_PATH"] = packDirectory
            .appendingPathComponent(pack.id, isDirectory: true)
            .appendingPathComponent(SpeechModelInstaller.modelFileName)
            .path
        environment["MAC_SPEECH_SAMPLE_RATE"] = String(pack.effectiveSampleRate)
        environment["MAC_SPEECH_LANGUAGE"] = self.locale
        environment["MAC_SPEECH_PROTOCOL"] = SpeechModelPack.supportedWireProtocol
        process.environment = environment

        let decoder = RunnerLineDecoder(
            maxLineBytes: configuration.maxOutputLineBytes,
            maxTranscriptCharacters: configuration.maxTranscriptCharacters
        )
        let outputHandle = outputPipe.fileHandleForReading
        outputHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                Task { @MainActor [weak self] in
                    self?.stdoutDidClose()
                }
                return
            }
            let messages = decoder.ingest(data)
            guard !messages.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                for message in messages {
                    self.handle(message)
                }
            }
        }

        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                self.processDidExit(status: status)
            }
        }

        let state = AudioPipeState(
            maxPreRollSamples: max(0, Int(Double(pack.effectiveSampleRate) * max(0, configuration.preRollMilliseconds) / 1000))
        )
        pipeState = state
        stdinHandle = inputPipe.fileHandleForWriting
        stdoutHandle = outputHandle
        self.process = process

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            outputHandle.readabilityHandler = nil
            cleanupHandles(terminate: false)
            self.process = nil
            self.stdinHandle = nil
            self.stdoutHandle = nil
            self.onPartial = nil
            self.onFinal = nil
            self.onError = nil
            throw SpeechBackendError(code: SpeechBackendErrorCode.runnerFailed.rawValue)
        }

        armStartupTimeout(generation: activeGeneration)
    }

    public func append(samples: [Float], sampleRate: Double) {
        guard !terminalDelivered, !didRequestFinish, let handle = stdinHandle else { return }
        guard !samples.isEmpty else { return }
        let packRate = Double(pack.effectiveSampleRate)
        let state = pipeState
        let threshold = configuration.speechThreshold
        let queue = audioQueue
        queue.async { [weak self] in
            guard let owner = self, !state.closed else { return }
            let converted: [Float]
            if sampleRate.isFinite, sampleRate > 0, sampleRate != packRate {
                converted = SpeechAudio.resample(samples, from: sampleRate, to: packRate)
            } else {
                converted = samples
            }
            guard !converted.isEmpty else { return }
            let failure: @Sendable () -> Void = {
                Task { @MainActor in
                    owner.deliverError(code: SpeechBackendErrorCode.runnerFailed.rawValue)
                }
            }

            if state.speechStarted {
                Self.write(converted, to: handle, state: state, onFailure: failure)
                return
            }

            state.preRoll.append(converted)
            let rms = SpeechAudio.rms(converted)
            guard rms >= threshold else { return }
            state.speechStarted = true
            let history = state.preRoll.drain()
            Self.write(history, to: handle, state: state, onFailure: failure)
        }
    }

    public func finish() {
        guard !terminalDelivered, !didRequestFinish else { return }
        didRequestFinish = true
        startupTask?.cancel()
        startupTask = nil
        let handle = stdinHandle
        let state = pipeState
        let queue = audioQueue
        queue.async {
            guard !state.closed else { return }
            state.closed = true
            if state.speechStarted {
                let remaining = state.preRoll.drain()
                if !remaining.isEmpty {
                    let data = SpeechAudio.pcm16Data(remaining)
                    try? handle?.write(contentsOf: data)
                }
            } else {
                state.preRoll.reset()
            }
            try? handle?.close()
        }
        armFinishTimeout()
    }

    public func cancel() {
        generation &+= 1
        terminalDelivered = true
        cancelTimers()
        onPartial = nil
        onFinal = nil
        onError = nil
        cleanupHandles(terminate: true)
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
    }

    // MARK: - Process lifecycle

    private func armStartupTimeout(generation activeGeneration: Int) {
        startupTask?.cancel()
        let seconds = max(0.05, configuration.startupTimeoutSeconds)
        startupTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard let self, self.generation == activeGeneration, !self.terminalDelivered, !self.receivedOutput else { return }
            self.deliverError(code: SpeechBackendErrorCode.runnerTimeout.rawValue)
        }
    }

    private func armFinishTimeout() {
        finishTask?.cancel()
        let seconds = max(0.05, configuration.finishTimeoutSeconds)
        finishTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard let self, !self.terminalDelivered else { return }
            if !self.latestPartial.isEmpty {
                self.deliverFinal(self.latestPartial)
            } else {
                self.deliverError(code: SpeechBackendErrorCode.finalTimeout.rawValue)
            }
        }
    }

    private func handle(_ message: SpeechRunnerMessage) {
        guard !terminalDelivered else { return }
        switch message {
        case .partial(let text):
            receivedOutput = true
            startupTask?.cancel()
            startupTask = nil
            latestPartial = text
            onPartial?(text)
        case .final(let text):
            receivedOutput = true
            startupTask?.cancel()
            startupTask = nil
            let resolved = text.isEmpty ? latestPartial : text
            if resolved.isEmpty {
                deliverError(code: SpeechBackendErrorCode.noSpeech.rawValue)
            } else {
                deliverFinal(resolved)
            }
        case .error(let code):
            receivedOutput = true
            deliverError(code: code)
        case .invalid:
            receivedOutput = true
            deliverError(code: SpeechBackendErrorCode.invalidOutput.rawValue)
        }
    }

    private func stdoutDidClose() {
        stdoutClosed = true
        guard !terminalDelivered else { return }
        if didRequestFinish {
            if !latestPartial.isEmpty {
                deliverFinal(latestPartial)
            } else {
                deliverError(code: SpeechBackendErrorCode.noSpeech.rawValue)
            }
        } else {
            deliverError(code: SpeechBackendErrorCode.runnerFailed.rawValue)
        }
    }

    private func processDidExit(status: Int32) {
        _ = status
        processExited = true
        guard !terminalDelivered else { return }
        // The stdout readability handler normally delivers trailing lines and
        // EOF first. If EOF is delayed, settle shortly after the exit.
        exitFallbackTask?.cancel()
        exitFallbackTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard let self, !self.terminalDelivered, !self.stdoutClosed else { return }
            self.stdoutDidClose()
        }
    }

    private func deliverFinal(_ text: String) {
        guard !terminalDelivered else { return }
        terminalDelivered = true
        cancelTimers()
        let callback = onFinal
        let partialCallback = onPartial
        onFinal = nil
        onPartial = nil
        onError = nil
        cleanupHandles(terminate: true)
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
        _ = partialCallback
        callback?(text)
    }

    private func deliverError(code: String) {
        guard !terminalDelivered else { return }
        terminalDelivered = true
        cancelTimers()
        let callback = onError
        onPartial = nil
        onFinal = nil
        onError = nil
        cleanupHandles(terminate: true)
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
        callback?(code)
    }

    private func cancelTimers() {
        startupTask?.cancel()
        startupTask = nil
        finishTask?.cancel()
        finishTask = nil
        exitFallbackTask?.cancel()
        exitFallbackTask = nil
    }

    private func cleanupHandles(terminate: Bool) {
        stdoutHandle?.readabilityHandler = nil
        stdoutHandle = nil
        let handle = stdinHandle
        let state = pipeState
        audioQueue.async {
            guard !state.closed else { return }
            state.closed = true
            try? handle?.close()
        }
        if terminate, let process {
            process.terminationHandler = nil
            if process.isRunning {
                let pid = process.processIdentifier
                process.terminate()
                Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .milliseconds(250))
                    if pid > 0, kill(pid, 0) == 0 {
                        _ = kill(pid, SIGKILL)
                    }
                }
            }
        } else if let process {
            process.terminationHandler = nil
        }
    }

    private nonisolated static func write(
        _ samples: [Float],
        to handle: FileHandle,
        state: AudioPipeState,
        onFailure: @escaping @Sendable () -> Void
    ) {
        guard !state.closed else { return }
        let data = SpeechAudio.pcm16Data(samples)
        guard !data.isEmpty else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            state.closed = true
            onFailure()
        }
    }
}

/// Shared state read and written only on the serial audio queue.
private final class AudioPipeState: @unchecked Sendable {
    var preRoll: AudioPreRollBuffer
    var speechStarted = false
    var closed = false

    init(maxPreRollSamples: Int = 0) {
        self.preRoll = AudioPreRollBuffer(maxSamples: maxPreRollSamples)
    }
}

enum SpeechRunnerMessage: Sendable, Equatable {
    case partial(String)
    case final(String)
    case error(String)
    case invalid
}

/// Splits stdout bytes into complete lines and decodes the JSON-lines
/// protocol off the main actor. Bounded so a broken runner cannot grow memory.
final class RunnerLineDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private let maxLineBytes: Int
    private let maxTranscriptCharacters: Int
    private var buffer = Data()
    private var failed = false

    init(maxLineBytes: Int, maxTranscriptCharacters: Int) {
        self.maxLineBytes = max(256, maxLineBytes)
        self.maxTranscriptCharacters = max(1, maxTranscriptCharacters)
    }

    private struct Payload: Decodable {
        var type: String
        var text: String?
        var code: String?
    }

    func ingest(_ data: Data) -> [SpeechRunnerMessage] {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return [] }
        buffer.append(data)
        var messages: [SpeechRunnerMessage] = []
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newlineIndex]
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            if line.count > maxLineBytes {
                failed = true
                messages.append(.invalid)
                return messages
            }
            if let message = decode(line: Data(line)) {
                messages.append(message)
            }
        }
        if buffer.count > maxLineBytes {
            failed = true
            messages.append(.invalid)
        }
        return messages
    }

    private func decode(line: Data) -> SpeechRunnerMessage? {
        var clean = line
        if clean.last == 0x0D {
            clean.removeLast()
        }
        if clean.isEmpty {
            return nil
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: clean) else {
            return .invalid
        }
        switch payload.type {
        case "partial":
            guard let text = payload.text else { return .invalid }
            guard text.count <= maxTranscriptCharacters else { return .invalid }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            return .partial(trimmed)
        case "final":
            let text = payload.text ?? ""
            guard text.count <= maxTranscriptCharacters else { return .invalid }
            return .final(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case "error":
            let code = Self.sanitizedCode(payload.code)
            return .error(code)
        default:
            // Unknown message types are ignored for forward compatibility.
            return nil
        }
    }

    static func sanitizedCode(_ raw: String?) -> String {
        guard let raw else { return SpeechBackendErrorCode.recognitionFailed.rawValue }
        let scalars = raw.lowercased().unicodeScalars.filter { scalar in
            (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
                || scalar.value == 95
        }
        let code = String(String.UnicodeScalarView(scalars.prefix(64)))
        return code.isEmpty ? SpeechBackendErrorCode.recognitionFailed.rawValue : code
    }
}
