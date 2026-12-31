import Foundation

/// Wires the pure voice-flow pieces together for one live microphone.
///
/// This class does not own the audio engine or the recognizer. The shell
/// feeds it microphone frames, partial transcripts, final transcripts and
/// playback levels, and implements the callbacks: sending `user.partial`,
/// `user.final`, steering text, local commands and direct stop controls.
///
/// One decision has one owner here:
/// - Swift decides audio framing, activity, echo, wake state, stable partial
///   revisions, endpoint candidates, instant command parsing and stop
///   controls;
/// - the engine decides intent, action authorization and turn replacement
///   from the emitted transcript events.
///
/// Nothing here logs or stores transcript content beyond the current
/// utterance, and all state is discarded on reset or once an utterance ends.
///
/// Audio frames should be mono Float samples at `vadConfig.sampleRate`
/// (16 kHz by default). If the capture rate differs, set
/// `VADConfig.sampleRate` to that rate when constructing the controller.
@MainActor
public final class VoiceFlowController {
    // MARK: Outputs

    /// Latest accepted partial transcript (after correction and wake removal).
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

    /// Rich transcript revision event with utterance ID, revision and stable
    /// prefix. Fires once per accepted partial and once per final boundary.
    public var onTranscript: ((VoiceTranscriptEvent) -> Void)?
    /// Local stop-speaking control ("stop talking", "quiet", "shush").
    public var onStopSpeaking: (() -> Void)?
    /// Fired when silence commits the current utterance, so the shell can
    /// end the recognizer's audio stream and ask for its late final.
    public var onEndpointCommit: (() -> Void)?
    /// Optional visible-label correction source. Nil is a no-op.
    public var textCorrector: ((String) -> String)?

    // MARK: State

    public let vadConfig: VADConfig
    public let endpointerConfig: EndpointerConfig
    public let wakeMatcher: WakePhraseMatcher
    public private(set) var alwaysListening: Bool
    /// When true, open-mic listening is disabled and every request must start
    /// with the wake phrase (or an explicit push-to-talk session start).
    public var ignoresSideConversation: Bool {
        didSet {
            guard oldValue != ignoresSideConversation else { return }
            resetFullUtterance()
        }
    }

    public private(set) var vad: VoiceActivityDetector
    public private(set) var endpointer: TurnEndpoint
    public private(set) var scheduler: SteeringScheduler
    public private(set) var echoGuard: EchoGuard
    public private(set) var levelMeter: AudioLevelMeter
    public private(set) var lastEndpointDecision: EndpointDecision = .keepListening

    /// Identifier of the utterance currently being transcribed.
    public private(set) var currentUtteranceID = ""
    /// Identifier of the most recent final boundary emitted.
    public private(set) var lastFinalUtteranceID: String?
    /// Revision counter of the current utterance; increases once per emitted
    /// partial and once for its final.
    public var partialRevision: Int { tracker.revision }
    /// Stable leading text accepted for the current utterance.
    public var stablePrefix: String { tracker.stablePrefix }

    /// True when input is accepted without a wake phrase: open-mic mode, or
    /// the current utterance has already been addressed.
    public var isAwake: Bool {
        get { !wakeRequired || woken }
        set {
            woken = newValue
            if !newValue {
                alwaysListening = false
                if ignoresSideConversation {
                    ignoresSideConversation = false
                }
            }
        }
    }
    public var isSpeaking: Bool { vad.isSpeaking }
    public var currentLevel: Float { levelMeter.level }
    public var latestPartial: String { tracker.acceptedText }

    private var wakeRequired: Bool { !alwaysListening || ignoresSideConversation }
    private var woken = false
    private var wakeNotified = false
    private var utteranceHadContent = false
    private var latestUtteranceText = ""
    private var lastPartialChangeMs: Double?
    private var currentEffectiveText = ""
    private var tracker = StablePartialTracker()
    private var emittedCommandCounts: [InstantCommand: Int] = [:]
    private var utteranceHandledLocally = false
    private var stopSpeakingEmitted = false
    private var committedUtteranceID: String?
    private var committedText: String?
    private var utteranceCounter = 0
    private var bargeInReported = false
    private var lastBargeInMs: Double?
    private var lastTimeMs: Double = 0

    public init(
        vadConfig: VADConfig = VADConfig(),
        endpointerConfig: EndpointerConfig = EndpointerConfig(),
        wakeMatcher: WakePhraseMatcher = WakePhraseMatcher(),
        echoGuard: EchoGuard = EchoGuard(),
        scheduler: SteeringScheduler = SteeringScheduler(),
        levelMeter: AudioLevelMeter = AudioLevelMeter(),
        alwaysListening: Bool = true,
        ignoresSideConversation: Bool = false
    ) {
        self.vadConfig = vadConfig
        self.endpointerConfig = endpointerConfig
        self.wakeMatcher = wakeMatcher
        self.alwaysListening = alwaysListening
        self.ignoresSideConversation = ignoresSideConversation
        self.woken = alwaysListening && !ignoresSideConversation
        self.vad = VoiceActivityDetector(config: vadConfig)
        self.endpointer = TurnEndpoint(config: endpointerConfig)
        self.echoGuard = echoGuard
        self.scheduler = scheduler
        self.levelMeter = levelMeter
    }

    // MARK: Audio

    /// Feeds one microphone block. Runs VAD, updates the level meter, checks
    /// for barge-in while the assistant is speaking and advances the endpoint
    /// clock so silence can commit even without a new partial.
    public func processAudio(samples: [Float], sampleRate: Double, at timeMs: Double) {
        _ = sampleRate
        lastTimeMs = timeMs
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
            if event == .speechStarted, currentUtteranceID.isEmpty {
                // Fresh user speech after a silence commit starts a new
                // utterance, so a repeated identical phrase is not mistaken
                // for a late revision of the previous one.
                committedUtteranceID = nil
                committedText = nil
            }
        }

        if wasPlaying, event == .speechStarted, !bargeInReported {
            if echoGuard.bargeInAllowed(micLevel: micLevel, nowMs: timeMs) {
                bargeInReported = true
                lastBargeInMs = timeMs
                onBargeIn?()
            }
        }

        if !currentEffectiveText.isEmpty {
            let decision = endpointer.update(partial: currentEffectiveText, nowMs: timeMs)
            lastEndpointDecision = decision
            if decision == .commit {
                commitFromSilence(currentEffectiveText)
            }
        }
    }

    /// Records the assistant's current playback level (0...1) for echo
    /// tracking. Call from the speech player's level callback.
    public func notePlayback(level: Float, at timeMs: Double) {
        lastTimeMs = timeMs
        let wasPlaying = echoGuard.isPlayingBack(at: timeMs)
        echoGuard.notePlayback(level: level, at: timeMs)
        let playing = echoGuard.isPlayingBack(at: timeMs)
        if !wasPlaying, playing {
            // New playback starts: previous human barge-in permission expires.
            lastBargeInMs = nil
        }
        if !playing {
            bargeInReported = false
        }
    }

    // MARK: Transcripts

    /// Feeds the latest partial transcript from the recognizer.
    public func processPartial(_ text: String, at timeMs: Double) {
        lastTimeMs = timeMs
        guard !isPlaybackEchoOnly(at: timeMs) else { return }
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty else { return }
        let corrected = Self.normalize(textCorrector?(normalized) ?? normalized)

        // A late partial revision of a committed utterance (silence final or
        // direct stop control) is ignored until a materially new utterance.
        if currentUtteranceID.isEmpty, let committed = committedText, !committed.isEmpty {
            if Self.isRevisionOfCommitted(corrected, committed: committed) {
                return
            }
            committedUtteranceID = nil
            committedText = nil
        }

        if currentUtteranceID.isEmpty {
            ensureUtterance()
        } else if !latestUtteranceText.isEmpty, corrected != latestUtteranceText,
                  !corrected.hasPrefix(latestUtteranceText), !latestUtteranceText.hasPrefix(corrected),
                  Self.firstWord(corrected) != Self.firstWord(latestUtteranceText) {
            // A fresh utterance began without the recognizer finalizing the
            // previous one. Clear per-utterance state, but stay awake when the
            // previous utterance was only the wake phrase.
            startNewUtterance(keepWake: !utteranceHadContent)
        }

        if corrected != latestUtteranceText {
            latestUtteranceText = corrected
            lastPartialChangeMs = timeMs
        }

        if handleDirectControl(corrected) {
            return
        }

        let silence = max(0, timeMs - (lastPartialChangeMs ?? timeMs))
        guard let effective = applyWakeGate(to: corrected, isFinal: false, silenceMs: silence) else { return }
        utteranceHadContent = true

        if let event = tracker.observe(effective, at: timeMs) {
            currentEffectiveText = event.text
            let transcript = VoiceTranscriptEvent(
                utteranceID: currentUtteranceID,
                revision: event.revision,
                kind: .partial,
                text: event.text,
                stablePrefix: event.stablePrefix
            )
            onPartial?(event.text)
            onTranscript?(transcript)
            processAcceptedPartial(event.text, at: timeMs)
        } else if effective == tracker.acceptedText, !currentEffectiveText.isEmpty {
            // Identical repeated partial: advance the silence endpoint clock.
            updateEndpoint(partial: currentEffectiveText, at: timeMs)
        }
    }

    /// Feeds the recognizer's final transcript for the utterance.
    ///
    /// If the endpoint already committed the text during silence, the late
    /// final is merged and ignored so the engine receives one final per
    /// utterance. A materially different final starts a new utterance.
    public func processFinal(_ text: String, at timeMs: Double? = nil) {
        let now = timeMs ?? lastTimeMs
        lastTimeMs = now
        guard !isPlaybackEchoOnly(at: now) else { return }

        let normalized = Self.normalize(text)
        let corrected = normalized.isEmpty ? "" : Self.normalize(textCorrector?(normalized) ?? normalized)

        if currentUtteranceID.isEmpty, let committed = committedText, !committed.isEmpty {
            if corrected.isEmpty || Self.isRevisionOfCommitted(corrected, committed: committed) {
                // Keep the committed text until new speech starts so repeated
                // late finals of the same utterance stay ignored.
                clearUtteranceContent()
                return
            }
            committedUtteranceID = nil
            committedText = nil
        }

        guard !corrected.isEmpty else {
            clearUtteranceContent()
            return
        }

        if handleDirectControl(corrected) {
            return
        }

        guard let effective = applyWakeGate(to: corrected, isFinal: true, silenceMs: .infinity) else {
            clearUtteranceContent()
            return
        }

        ensureUtterance()
        utteranceHadContent = true

        let commands = InstantCommandRouter.parseSequence(effective)
        if !commands.isEmpty {
            emitInstantCommands(commands)
            clearUtteranceContent()
            return
        }

        let utteranceID = currentUtteranceID
        let revision = tracker.finalRevision()
        let transcript = VoiceTranscriptEvent(
            utteranceID: utteranceID,
            revision: revision,
            kind: .final,
            text: effective,
            stablePrefix: effective
        )
        lastFinalUtteranceID = utteranceID
        _ = scheduler.finalize(partial: effective)
        clearUtteranceContent()
        onTranscript?(transcript)
        onFinal?(effective)
    }

    // MARK: Modes

    /// Switches between always-listening (default) and wake-phrase mode.
    /// Changing modes ends the current utterance.
    public func setAlwaysListening(_ enabled: Bool) {
        alwaysListening = enabled
        woken = enabled && !ignoresSideConversation
        resetFullUtterance()
    }

    /// Applies both listening preferences at once. Changing either ends the
    /// current utterance.
    public func configure(alwaysListening: Bool, ignoresSideConversation: Bool) {
        guard self.alwaysListening != alwaysListening || self.ignoresSideConversation != ignoresSideConversation else {
            return
        }
        self.ignoresSideConversation = ignoresSideConversation
        self.alwaysListening = alwaysListening
        woken = alwaysListening && !ignoresSideConversation
        resetFullUtterance()
    }

    /// Ends the current utterance, clears playback tracking, VAD, endpoint,
    /// scheduler and levels, and returns to the configured listening mode.
    /// Callbacks and the configured wake phrases are kept.
    public func reset() {
        vad.reset()
        echoGuard.reset()
        levelMeter.reset()
        woken = alwaysListening && !ignoresSideConversation
        committedUtteranceID = nil
        committedText = nil
        bargeInReported = false
        lastBargeInMs = nil
        lastTimeMs = 0
        lastFinalUtteranceID = nil
        resetFullUtterance()
    }

    // MARK: Utterance handling

    private func handleDirectControl(_ text: String) -> Bool {
        guard let control = StopControlRouter.parse(text) else { return false }
        ensureUtterance()
        let utteranceID = currentUtteranceID
        switch control {
        case .stopSpeaking:
            if !stopSpeakingEmitted {
                stopSpeakingEmitted = true
                onStopSpeaking?()
            }
        case .stopListening:
            emitInstantCommands([.stopListening])
        }
        committedUtteranceID = utteranceID
        committedText = text
        lastFinalUtteranceID = utteranceID
        clearUtteranceContent()
        if control == .stopListening {
            woken = false
        }
        onEndpointCommit?()
        return true
    }

    private func processAcceptedPartial(_ text: String, at timeMs: Double) {
        let commands = InstantCommandRouter.parseSequence(text)
        if !commands.isEmpty {
            utteranceHandledLocally = true
            emitInstantCommands(commands)
            // Still advance the endpoint so a local backend can finish the
            // utterance, even though no text is sent to the engine.
            updateEndpoint(partial: text, at: timeMs)
            return
        }

        if let steer = scheduler.offer(partial: text, nowMs: timeMs) {
            onSteer?(steer)
        }
        updateEndpoint(partial: text, at: timeMs)
    }

    private func updateEndpoint(partial text: String, at timeMs: Double) {
        let decision = endpointer.update(partial: text, nowMs: timeMs)
        lastEndpointDecision = decision
        if decision == .commit {
            commitFromSilence(text)
        }
    }

    private func commitFromSilence(_ text: String) {
        guard !currentUtteranceID.isEmpty else { return }
        let normalized = Self.normalize(text)
        guard !normalized.isEmpty else { return }
        let utteranceID = currentUtteranceID
        let revision = tracker.finalRevision()
        let transcript = VoiceTranscriptEvent(
            utteranceID: utteranceID,
            revision: revision,
            kind: .final,
            text: normalized,
            stablePrefix: normalized
        )
        lastFinalUtteranceID = utteranceID
        let handledLocally = utteranceHandledLocally
        committedUtteranceID = utteranceID
        committedText = normalized
        _ = scheduler.finalize(partial: normalized)
        clearUtteranceContent()
        if handledLocally {
            // Instant commands were already dispatched once; closing the
            // backend stream must not send the command text to the engine.
            onEndpointCommit?()
            return
        }
        onTranscript?(transcript)
        onFinal?(normalized)
        onEndpointCommit?()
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

    private func ensureUtterance() {
        guard currentUtteranceID.isEmpty else { return }
        utteranceCounter += 1
        currentUtteranceID = "u-\(utteranceCounter)"
        committedUtteranceID = nil
        committedText = nil
        resetPartialState()
    }

    private func startNewUtterance(keepWake: Bool) {
        let keepAwake = keepWake && woken
        resetPartialState()
        currentUtteranceID = ""
        committedUtteranceID = nil
        committedText = nil
        utteranceHadContent = false
        if !keepAwake, wakeRequired {
            woken = false
        }
        ensureUtterance()
        if keepAwake {
            woken = true
        }
    }

    private func resetPartialState() {
        endpointer.reset()
        scheduler.reset()
        tracker.reset()
        currentEffectiveText = ""
        latestUtteranceText = ""
        lastPartialChangeMs = nil
        wakeNotified = false
        utteranceHadContent = false
        emittedCommandCounts = [:]
        utteranceHandledLocally = false
        stopSpeakingEmitted = false
        lastEndpointDecision = .keepListening
    }

    private func clearUtteranceContent(keepWake: Bool = false) {
        resetPartialState()
        currentUtteranceID = ""
        if !keepWake, wakeRequired {
            woken = false
        }
    }

    private func resetFullUtterance() {
        resetPartialState()
        currentUtteranceID = ""
        utteranceHadContent = false
        if wakeRequired {
            woken = false
        }
    }

    // MARK: Echo and text helpers

    private func isPlaybackEchoOnly(at timeMs: Double) -> Bool {
        guard echoGuard.isPlayingBack(at: timeMs) else { return false }
        if let lastBargeIn = lastBargeInMs, timeMs - lastBargeIn <= 2_500 {
            return false
        }
        return true
    }

    private static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func firstWord(_ text: String) -> Substring? {
        text.split(whereSeparator: { $0.isWhitespace }).first
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
    }

    /// Whether `text` is a late revision of an utterance already committed by
    /// silence or a direct control. Extensions and one-word tail variants
    /// count as the same utterance; a different phrase does not.
    static func isRevisionOfCommitted(_ text: String, committed: String) -> Bool {
        let a = tokens(text)
        let b = tokens(committed)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if a.starts(with: b) || b.starts(with: a) { return true }
        let shared = min(a.count, b.count)
        guard shared >= 1 else { return false }
        for index in 0..<(shared - 1) where a[index] != b[index] {
            return false
        }
        let tailA = a[shared - 1]
        let tailB = b[shared - 1]
        if tailA == tailB { return true }
        return tailA.hasPrefix(tailB) || tailB.hasPrefix(tailA)
    }
}
