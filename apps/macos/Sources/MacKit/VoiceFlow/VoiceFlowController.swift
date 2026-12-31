import Foundation

/// Wires the pure voice-flow pieces together for one live microphone.
///
/// This class does not own the audio engine or the recognizer. The shell
/// feeds it microphone frames, partial transcripts, final transcripts and
/// playback levels, and implements the callbacks: sending `user.partial`,
/// `user.final`, `user.interrupt`, steering text, and local commands.
///
/// Nothing here logs or stores transcript content beyond the current
/// utterance, and all state is discarded on reset or once an utterance ends.
///
/// Audio frames should be mono Float samples at `vadConfig.sampleRate`
/// (16 kHz by default). If the capture rate differs, set
/// `VADConfig.sampleRate` to that rate when constructing the controller.
@MainActor
public final class VoiceFlowController {
    public enum TranscriptMode {
        case interactive
        /// Use recognizer finals in an explicit capture session and leave
        /// action authorization to the engine.
        case engineRouted
    }

    private let transcriptMode: TranscriptMode

    // MARK: Outputs

    /// Latest accepted partial transcript (after wake-phrase removal).
    public var onPartial: ((String) -> Void)?
    /// Sentence-so-far worth sending as mid-flight steering.
    public var onSteer: ((String) -> Void)?
    /// Final text for the engine (`user.final`).
    public var onFinal: ((String) -> Void)?
    /// A local instant command (open app, stop, cancel, notch, scroll).
    public var onCommand: ((InstantCommand) -> Void)?
    /// The wake phrase was spoken or the wake phrase ended an utterance.
    public var onWake: (() -> Void)?
    /// The user spoke over playback.
    public var onBargeIn: (() -> Void)?
    /// Smoothed 0...1 microphone level for the meter.
    public var onLevel: ((Float) -> Void)?

    // MARK: State

    public let vadConfig: VADConfig
    public let endpointerConfig: EndpointerConfig
    public let wakeMatcher: WakePhraseMatcher
    public private(set) var alwaysListening: Bool

    public private(set) var vad: VoiceActivityDetector
    public private(set) var endpointer: TurnEndpoint
    public private(set) var scheduler: SteeringScheduler
    public private(set) var echoGuard: EchoGuard
    public private(set) var levelMeter: AudioLevelMeter
    public private(set) var lastEndpointDecision: EndpointDecision = .keepListening

    /// True when input is accepted without a wake phrase: always-listening
    /// mode, or the current utterance has already been addressed.
    ///
    /// Setting it to `false` leaves always-listening mode and starts
    /// requiring the wake phrase on the next utterance; setting it to `true`
    /// marks the current utterance as addressed (or keeps always-listening
    /// mode on).
    public var isAwake: Bool {
        get { alwaysListening || woken }
        set {
            woken = newValue
            if !newValue {
                alwaysListening = false
            }
        }
    }
    public var isSpeaking: Bool { vad.isSpeaking }
    public var currentLevel: Float { levelMeter.level }
    public var latestPartial: String { latestUtteranceText }

    private var woken = false
    private var latestUtteranceText = ""
    private var lastPartialChangeMs: Double?
    private var wakeNotified = false
    private var utteranceHadContent = false
    private var emittedCommandCounts: [InstantCommand: Int] = [:]
    private var committedOnSilence = false
    private var bargeInReported = false

    public init(
        vadConfig: VADConfig = VADConfig(),
        endpointerConfig: EndpointerConfig = EndpointerConfig(),
        wakeMatcher: WakePhraseMatcher = WakePhraseMatcher(),
        echoGuard: EchoGuard = EchoGuard(),
        scheduler: SteeringScheduler = SteeringScheduler(),
        levelMeter: AudioLevelMeter = AudioLevelMeter(),
        alwaysListening: Bool = true,
        transcriptMode: TranscriptMode = .interactive
    ) {
        self.transcriptMode = transcriptMode
        self.vadConfig = vadConfig
        self.endpointerConfig = endpointerConfig
        self.wakeMatcher = wakeMatcher
        self.alwaysListening = alwaysListening
        self.woken = alwaysListening
        self.vad = VoiceActivityDetector(config: vadConfig)
        self.endpointer = TurnEndpoint(config: endpointerConfig)
        self.echoGuard = echoGuard
        self.scheduler = scheduler
        self.levelMeter = levelMeter
    }

    // MARK: Audio

    /// Feeds one microphone block. Runs VAD, updates the level meter and
    /// checks for barge-in while the assistant is speaking.
    ///
    /// `onBargeIn` fires once per speech onset, only after VAD confirms
    /// speech and the echo guard agrees the mic is not just playback leaking
    /// back. It re-arms once playback has decayed to silence.
    public func processAudio(samples: [Float], sampleRate: Double, at timeMs: Double) {
        _ = sampleRate
        let rms = AudioMath.rms(samples)
        let smoothed = levelMeter.push(rms: rms, nowMs: timeMs)
        onLevel?(smoothed)

        let event = vad.process(frame: samples, at: timeMs)
        let micLevel = AudioMath.normalized(rms: rms)

        let wasPlaying = echoGuard.isPlayingBack(at: timeMs)
        // Playback level zero means "no new speaker callback this block"; the
        // guard keeps decaying and learns from the current pair.
        echoGuard.observe(micLevel: micLevel, playbackLevel: 0, nowMs: timeMs)

        if !wasPlaying {
            bargeInReported = false
            return
        }
        guard event == .speechStarted, !bargeInReported else { return }
        if echoGuard.bargeInAllowed(micLevel: micLevel, nowMs: timeMs) {
            bargeInReported = true
            onBargeIn?()
        }
    }

    /// Records the assistant's current playback level (0...1) for echo
    /// tracking. Call from the speech player's level callback.
    public func notePlayback(level: Float, at timeMs: Double) {
        echoGuard.notePlayback(level: level, at: timeMs)
        if !echoGuard.isPlayingBack(at: timeMs) {
            bargeInReported = false
        }
    }

    // MARK: Transcripts

    /// Feeds the latest partial transcript from the recognizer.
    public func processPartial(_ text: String, at timeMs: Double) {
        let trimmed = Self.normalize(text)
        if transcriptMode == .engineRouted {
            guard !trimmed.isEmpty, trimmed != latestUtteranceText else { return }
            latestUtteranceText = trimmed
            onPartial?(trimmed)
            return
        }
        if !trimmed.isEmpty, !latestUtteranceText.isEmpty, trimmed != latestUtteranceText,
           !trimmed.hasPrefix(latestUtteranceText), !latestUtteranceText.hasPrefix(trimmed),
           Self.firstWord(trimmed) != Self.firstWord(latestUtteranceText) {
            // A fresh utterance began without the recognizer finalizing the
            // previous one (for example after an instant command stopped
            // listening). Clear per-utterance state so nothing is deduped,
            // throttled or left awake from the previous utterance. Requiring
            // a different first word keeps ordinary recognition revisions
            // from looking like a new utterance. If the previous utterance
            // was only the wake phrase, stay awake for this one.
            resetUtterance(keepingWake: !utteranceHadContent)
        }
        if trimmed != latestUtteranceText {
            latestUtteranceText = trimmed
            lastPartialChangeMs = timeMs
        }
        guard !trimmed.isEmpty else { return }

        let silence = max(0, timeMs - (lastPartialChangeMs ?? timeMs))
        guard let effective = applyWakeGate(to: trimmed, isFinal: false, silenceMs: silence) else { return }
        handlePartial(effective, at: timeMs)
    }

    /// Feeds the recognizer's final transcript for the utterance.
    ///
    /// If the endpoint already committed the text during silence, the late
    /// final is ignored so the engine does not receive the same turn twice.
    public func processFinal(_ text: String) {
        if transcriptMode == .engineRouted {
            let trimmed = Self.normalize(text)
            resetUtterance()
            if !trimmed.isEmpty {
                onFinal?(trimmed)
            }
            return
        }

        let wasCommitted = committedOnSilence
        committedOnSilence = false
        guard !wasCommitted else {
            resetUtterance()
            return
        }

        let trimmed = Self.normalize(text)
        guard !trimmed.isEmpty else {
            resetUtterance()
            return
        }
        guard let effective = applyWakeGate(to: trimmed, isFinal: true, silenceMs: .infinity) else {
            resetUtterance()
            return
        }

        let commands = InstantCommandRouter.parseSequence(effective)
        if !commands.isEmpty {
            emitInstantCommands(commands)
            resetUtterance()
            return
        }

        // The final supersedes steering; drop whatever was still pending.
        _ = scheduler.finalize(partial: effective)
        onFinal?(effective)
        resetUtterance()
    }

    // MARK: Modes

    /// Switches between always-listening (default) and wake-phrase mode.
    /// Changing modes ends the current utterance.
    public func setAlwaysListening(_ enabled: Bool) {
        alwaysListening = enabled
        woken = enabled
        resetUtterance()
    }

    /// Ends the current utterance, clears playback tracking, VAD, endpoint,
    /// scheduler and levels, and returns to the configured listening mode.
    /// Callbacks and the configured wake phrases are kept.
    public func reset() {
        vad.reset()
        echoGuard.reset()
        levelMeter.reset()
        woken = false
        committedOnSilence = false
        bargeInReported = false
        latestUtteranceText = ""
        lastPartialChangeMs = nil
        lastEndpointDecision = .keepListening
        resetUtterance()
    }

    // MARK: Utterance handling

    private func handlePartial(_ text: String, at timeMs: Double) {
        utteranceHadContent = true
        onPartial?(text)

        let commands = InstantCommandRouter.parseSequence(text)
        if !commands.isEmpty {
            emitInstantCommands(commands)
            lastEndpointDecision = .keepListening
            return
        }

        if let steer = scheduler.offer(partial: text, nowMs: timeMs) {
            onSteer?(steer)
        }

        let decision = endpointer.update(partial: text, nowMs: timeMs)
        lastEndpointDecision = decision
        if decision == .commit {
            onFinal?(text)
            resetUtterance()
            committedOnSilence = true
        }
    }

    /// Applies the wake phrase rules. Returns the text to process, or nil
    /// when the utterance should be ignored (not addressed yet, or only the
    /// wake phrase).
    private func applyWakeGate(to text: String, isFinal: Bool, silenceMs: Double) -> String? {
        switch wakeMatcher.match(partial: text, isFinal: isFinal, silenceMs: silenceMs) {
        case .wakeOnly:
            noteWake()
            return nil
        case .addressed(let remainder):
            noteWake()
            let trimmed = Self.normalize(remainder)
            return trimmed.isEmpty ? nil : trimmed
        case .notAddressed:
            return isAwake ? text : nil
        }
    }

    private func noteWake() {
        woken = true
        guard !wakeNotified else { return }
        wakeNotified = true
        onWake?()
    }

    /// Emits only command occurrences not already emitted for this utterance,
    /// so a partial "open calculator" followed by the final "Open calculator."
    /// acts once while "scroll down and scroll down" still scrolls twice.
    private func emitInstantCommands(_ commands: [InstantCommand]) {
        var seen: [InstantCommand: Int] = [:]
        for command in commands {
            let occurrence = (seen[command] ?? 0) + 1
            seen[command] = occurrence
            let alreadyEmitted = emittedCommandCounts[command] ?? 0
            guard occurrence > alreadyEmitted else { continue }
            emittedCommandCounts[command] = occurrence
            onCommand?(command)
        }
    }

    private func resetUtterance(keepingWake: Bool = false) {
        endpointer.reset()
        scheduler.reset()
        latestUtteranceText = ""
        lastPartialChangeMs = nil
        wakeNotified = false
        utteranceHadContent = false
        emittedCommandCounts = [:]
        lastEndpointDecision = .keepListening
        if !alwaysListening, !keepingWake {
            woken = false
        }
    }

    private static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func firstWord(_ text: String) -> Substring? {
        text.split(whereSeparator: { $0.isWhitespace }).first
    }
}
