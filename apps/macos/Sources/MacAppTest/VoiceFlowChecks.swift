import Foundation
import MacKit

/// Deterministic checks for the voice-flow layer: VAD, adaptive endpointing,
/// wake phrase matching, echo guard, steering scheduler, audio level meter,
/// instant command router and the controller that composes them. No audio
/// hardware or permissions are touched.
enum VoiceFlowChecks {
    @MainActor
    static func register() {
        registerVADChecks()
        registerEndpointerChecks()
        registerWakePhraseChecks()
        registerEchoGuardChecks()
        registerSteeringChecks()
        registerAudioLevelChecks()
        registerInstantCommandChecks()
        registerControllerChecks()
        registerUnifiedPipelineChecks()
    }

    // MARK: - VAD

    @MainActor
    private static func registerVADChecks() {
        check("voice.vad starts after minSpeechMs and ends after minSilenceMs") {
            var vad = VoiceActivityDetector()
            let voiced = sineFrame(frequency: 440, amplitude: 0.2)
            let silent = [Float](repeating: 0, count: 320)

            var time = 0.0
            for _ in 0..<9 {
                try expectEqual(vad.process(frame: voiced, at: time), .none, "VAD must stay quiet before minSpeechMs")
                time += 20
            }
            try expect(!vad.isSpeaking, "VAD speaks only after 200 ms of voiced frames")
            try expectEqual(vad.process(frame: voiced, at: time), .speechStarted, "10th voiced frame starts speech")
            time += 20
            try expect(vad.isSpeaking, "VAD is speaking after speechStarted")

            for index in 0..<24 {
                try expectEqual(vad.process(frame: silent, at: time), .none, "silence frame \(index) must not end speech early")
                time += 20
            }
            try expect(vad.isSpeaking, "VAD stays speaking through 480 ms of silence")
            try expectEqual(vad.process(frame: silent, at: time), .speechEnded, "25th silent frame ends speech at 500 ms")
            try expect(!vad.isSpeaking, "VAD is idle after speechEnded")
        }

        check("voice.vad ignores single blips and short gaps") {
            var vad = VoiceActivityDetector()
            let voiced = sineFrame(frequency: 440, amplitude: 0.2)
            let silent = [Float](repeating: 0, count: 320)

            var time = 0.0
            for _ in 0..<5 {
                try expectEqual(vad.process(frame: voiced, at: time), .none, "a 100 ms blip must not start speech")
                time += 20
            }
            try expectEqual(vad.process(frame: silent, at: time), .none, "silence after a blip is quiet")
            time += 20
            // The blip's voiced time was discarded, so nine fresh frames are
            // still short of minSpeechMs.
            for _ in 0..<9 {
                try expectEqual(vad.process(frame: voiced, at: time), .none, "voiced time restarts after a blip")
                time += 20
            }
            try expectEqual(vad.process(frame: voiced, at: time), .speechStarted, "a full 200 ms starts speech")
            time += 20

            for _ in 0..<5 {
                try expectEqual(vad.process(frame: silent, at: time), .none, "a 100 ms gap does not end speech")
                time += 20
            }
            try expect(vad.isSpeaking, "VAD still speaking after a short gap")
            try expectEqual(vad.process(frame: voiced, at: time), .none, "speech resumes without a new start event")

            time += 20
            for index in 0..<24 {
                try expectEqual(vad.process(frame: silent, at: time), .none, "silence frame \(index) must not end speech early")
                time += 20
            }
            try expectEqual(vad.process(frame: silent, at: time), .speechEnded, "resumed speech still ends at 500 ms of silence")
            try expect(!vad.isSpeaking, "VAD is idle again")
        }

        check("voice.vad rejects noise above the adaptive floor and high zero-crossing noise") {
            var vad = VoiceActivityDetector()
            let quietHum = sineFrame(frequency: 300, amplitude: 0.02)       // rms ~0.014, below threshold
            let louderHum = sineFrame(frequency: 300, amplitude: 0.035)     // rms ~0.0247, below adapted threshold
            let speech = sineFrame(frequency: 300, amplitude: 0.12)         // rms ~0.0849

            var time = 0.0
            for _ in 0..<200 {
                try expectEqual(vad.process(frame: quietHum, at: time), .none, "quiet hum is never speech")
                time += 20
            }
            try expect(vad.noiseFloor > 0.012, "noise floor learns from quiet frames, got \(vad.noiseFloor)")
            try expect(vad.speechThreshold > 0.024, "noise floor raises the threshold, got \(vad.speechThreshold)")

            for _ in 0..<15 {
                try expectEqual(vad.process(frame: louderHum, at: time), .none, "hum raised above the base threshold stays unvoiced")
                time += 20
            }
            try expect(!vad.isSpeaking, "adapted detector ignores hum")
            try expect(vad.noiseFloor > 0.012, "hum below threshold does not erase the noise floor")

            for index in 0..<10 {
                let event = vad.process(frame: speech, at: time)
                time += 20
                if index < 9 {
                    try expectEqual(event, .none, "loud tone warms up")
                } else {
                    try expectEqual(event, .speechStarted, "loud tone starts speech after 200 ms")
                }
            }

            var noisy = VoiceActivityDetector()
            let alternating = (0..<320).map { index in Float(index % 2 == 0 ? 1.0 : -1.0) }
            time = 0.0
            for _ in 0..<15 {
                try expectEqual(noisy.process(frame: alternating, at: time), .none, "high zero-crossing rate is not speech")
                time += 20
            }
            try expect(!noisy.isSpeaking, "broadband noise stays unvoiced")
        }

        check("voice.vad reset clears state") {
            var vad = VoiceActivityDetector()
            let voiced = sineFrame(frequency: 440, amplitude: 0.2)
            let silent = [Float](repeating: 0, count: 320)
            var time = 0.0
            for _ in 0..<10 {
                _ = vad.process(frame: voiced, at: time)
                time += 20
            }
            try expect(vad.isSpeaking, "detector started before reset")
            vad.reset()
            try expect(!vad.isSpeaking, "reset clears speaking")
            try expectEqual(vad.noiseFloor, 0, "reset clears the noise floor")
            for _ in 0..<9 {
                try expectEqual(vad.process(frame: voiced, at: time), .none, "counters restart after reset")
                time += 20
            }
            try expectEqual(vad.process(frame: voiced, at: time), .speechStarted, "speech starts again after reset")
            try expectEqual(vad.process(frame: [], at: time), .none, "empty frames are ignored")
            _ = vad.process(frame: silent, at: time)
        }
    }

    // MARK: - Turn endpoint

    @MainActor
    private static func registerEndpointerChecks() {
        check("voice.endpoint waits for baseSilenceMs on a finished sentence") {
            var endpoint = TurnEndpoint()
            try expectEqual(endpoint.update(partial: "open notes.", nowMs: 0), .keepListening, "just changed")
            try expectEqual(endpoint.update(partial: "open notes.", nowMs: 300), .keepListening, "before the hint window")
            try expectEqual(endpoint.update(partial: "open notes.", nowMs: 320), .commitSoon, "hint near the threshold")
            try expectEqual(endpoint.requiredSilenceMs, 450, "sentence punctuation uses baseSilenceMs")
            try expectEqual(endpoint.update(partial: "open notes.", nowMs: 450), .commit, "commit at baseSilenceMs")
        }

        check("voice.endpoint makes continuation words, commas, ellipses and dashes wait longer") {
            for text in ["open notes and", "open the notes,", "wait...", "open the notes —", "so then"] {
                var endpoint = TurnEndpoint()
                try expect(endpoint.isContinuation == false, "no text yet")
                try expectEqual(endpoint.update(partial: text, nowMs: 0), .keepListening, "just changed: \(text)")
                try expect(endpoint.isContinuation, "should be a continuation: \(text)")
                try expectEqual(endpoint.requiredSilenceMs, 1800, "continuation silence for \(text)")
                try expectEqual(endpoint.update(partial: text, nowMs: 1000), .keepListening, "still waiting for \(text)")
                try expectEqual(endpoint.update(partial: text, nowMs: 1300), .commitSoon, "hint for \(text)")
                try expectEqual(endpoint.update(partial: text, nowMs: 1800), .commit, "commit for \(text)")
            }
        }

        check("voice.endpoint uses short waits for sentence punctuation and four or more words") {
            var punctuated = TurnEndpoint()
            try expectEqual(punctuated.update(partial: "open notes!", nowMs: 0), .keepListening, "just changed")
            try expectEqual(punctuated.requiredSilenceMs, 450, "punctuation is a sentence ending")
            try expectEqual(punctuated.update(partial: "open notes!", nowMs: 450), .commit, "commit at 450 ms")

            var fourWords = TurnEndpoint()
            try expectEqual(fourWords.update(partial: "open the notes app", nowMs: 0), .keepListening, "just changed")
            try expectEqual(fourWords.requiredSilenceMs, 450, "four words use baseSilenceMs")
            try expectEqual(fourWords.update(partial: "open the notes app", nowMs: 320), .commitSoon, "hint")
            try expectEqual(fourWords.update(partial: "open the notes app", nowMs: 450), .commit, "commit")

            var shortText = TurnEndpoint()
            try expectEqual(shortText.update(partial: "open notes", nowMs: 0), .keepListening, "two words, no punctuation")
            try expectEqual(shortText.requiredSilenceMs, 700, "short utterance wait")
            try expectEqual(shortText.update(partial: "open notes", nowMs: 480), .keepListening, "just under 70%")
            try expectEqual(shortText.update(partial: "open notes", nowMs: 500), .commitSoon, "hint after 70%")
            try expectEqual(shortText.update(partial: "open notes", nowMs: 700), .commit, "commit at shortUtteranceMs")
        }

        check("voice.endpoint keeps the silence clock while the partial is unchanged") {
            var endpoint = TurnEndpoint()
            try expectEqual(endpoint.update(partial: "open the notes app", nowMs: 0), .keepListening, "first partial")
            try expectEqual(endpoint.update(partial: "  open   the notes app ", nowMs: 300), .keepListening, "same text after whitespace normalization")
            try expectEqual(endpoint.update(partial: "open the notes app", nowMs: 450), .commit, "unchanged text commits at 450 ms")
            try expect(!endpoint.isContinuation, "five words ending in a noun are not a continuation")
        }

        check("voice.endpoint resets the clock on new text and clears on empty or reset") {
            var endpoint = TurnEndpoint()
            try expectEqual(endpoint.update(partial: "open the notes app", nowMs: 0), .keepListening, "first partial")
            try expectEqual(endpoint.update(partial: "open the notes app now", nowMs: 400), .keepListening, "new text restarts the clock")
            try expectEqual(endpoint.update(partial: "open the notes app now", nowMs: 700), .keepListening, "300 ms after the change is before the hint window")
            try expectEqual(endpoint.update(partial: "open the notes app now", nowMs: 800), .commitSoon, "400 ms after the change is in the hint window")
            try expectEqual(endpoint.update(partial: "open the notes app now", nowMs: 860), .commit, "450 ms after the change commits")
            try expectEqual(endpoint.update(partial: "", nowMs: 900), .keepListening, "empty partial clears")
            try expect(!endpoint.hasText, "empty partial has no text")
            try expectEqual(endpoint.update(partial: "scroll down.", nowMs: 1000), .keepListening, "fresh start")
            endpoint.reset()
            try expect(!endpoint.hasText, "reset clears text")
            try expectEqual(endpoint.requiredSilenceMs, 0, "reset clears timing")
            try expectEqual(endpoint.update(partial: "open it.", nowMs: 1100), .keepListening, "text after reset starts fresh")
        }
    }

    // MARK: - Wake phrase

    @MainActor
    private static func registerWakePhraseChecks() {
        check("voice.wake matches exact phrases only at the start") {
            let matcher = WakePhraseMatcher()
            try expectEqual(matcher.match(partial: "hey mac", isFinal: true, silenceMs: 0), .wakeOnly, "hey mac")
            try expectEqual(matcher.match(partial: "Hi, Mac!", isFinal: true, silenceMs: 0), .wakeOnly, "hi mac with punctuation")
            try expectEqual(matcher.match(partial: "Okay Mac.", isFinal: true, silenceMs: 0), .wakeOnly, "okay mac")
            try expectEqual(matcher.match(partial: "ok mac", isFinal: true, silenceMs: 0), .wakeOnly, "ok mac")
            try expectEqual(matcher.match(partial: "hey mac open safari", isFinal: false, silenceMs: 0), .addressed(remainder: "open safari"), "addressed mid-stream")
            try expectEqual(matcher.match(partial: "Hi, Mac! Open Notes.", isFinal: true, silenceMs: 0), .addressed(remainder: "open notes"), "remainder is normalized")
            try expectEqual(matcher.match(partial: "oh hey mac", isFinal: true, silenceMs: 0), .notAddressed, "must be at the start")
            try expectEqual(matcher.match(partial: "say hey mac", isFinal: true, silenceMs: 0), .notAddressed, "not inside a sentence")
            try expectEqual(matcher.match(partial: "", isFinal: true, silenceMs: 0), .notAddressed, "empty")
            try expectEqual(matcher.match(partial: "hey", isFinal: true, silenceMs: 0), .notAddressed, "partial phrase on final")
            try expectEqual(matcher.match(partial: "hey mac", isFinal: false, silenceMs: 0), .notAddressed, "growing partial does not wake yet")
            try expectEqual(matcher.match(partial: "hey mac", isFinal: false, silenceMs: 349), .notAddressed, "just under wake silence")
            try expectEqual(matcher.match(partial: "hey mac", isFinal: false, silenceMs: 350), .wakeOnly, "wakes after 350 ms of silence")
        }

        check("voice.wake tolerates one edit on three-plus letter words, exact on short words") {
            let matcher = WakePhraseMatcher()
            try expectEqual(matcher.match(partial: "hey mack", isFinal: true, silenceMs: 0), .wakeOnly, "extra letter in mac")
            try expectEqual(matcher.match(partial: "hay mac", isFinal: true, silenceMs: 0), .wakeOnly, "substitution in hey")
            try expectEqual(matcher.match(partial: "hey mak", isFinal: true, silenceMs: 0), .wakeOnly, "substitution in mac")
            try expectEqual(matcher.match(partial: "hey mca open notes", isFinal: false, silenceMs: 0), .addressed(remainder: "open notes"), "adjacent swap")
            try expectEqual(matcher.match(partial: "heey mac", isFinal: true, silenceMs: 0), .wakeOnly, "insertion in hey")
            try expectEqual(matcher.match(partial: "okey mac", isFinal: true, silenceMs: 0), .wakeOnly, "substitution in okay")
            try expectEqual(matcher.match(partial: "ho mac", isFinal: true, silenceMs: 0), .notAddressed, "short words are exact (hi)")
            try expectEqual(matcher.match(partial: "oh mac", isFinal: true, silenceMs: 0), .notAddressed, "short words are exact (ok)")
            try expectEqual(matcher.match(partial: "hey macaroni", isFinal: true, silenceMs: 0), .notAddressed, "too many edits")
            try expectEqual(matcher.match(partial: "hey", isFinal: true, silenceMs: 0), .notAddressed, "one word is not the phrase")
        }

        check("voice.wake waits while the phrase is still growing") {
            let matcher = WakePhraseMatcher()
            try expectEqual(matcher.match(partial: "he", isFinal: false, silenceMs: 500), .notAddressed, "first word still forming")
            try expectEqual(matcher.match(partial: "hey ma", isFinal: false, silenceMs: 500), .notAddressed, "second word still forming")
            try expectEqual(matcher.match(partial: "hey", isFinal: false, silenceMs: 500), .notAddressed, "phrase not finished")
            try expectEqual(matcher.match(partial: "okay ma", isFinal: false, silenceMs: 0), .notAddressed, "prefix of a word is not a match yet")
            try expectEqual(matcher.match(partial: "okay mac", isFinal: false, silenceMs: 350), .wakeOnly, "settled phrase wakes")
            try expectEqual(matcher.match(partial: "hey ma", isFinal: true, silenceMs: 0), .wakeOnly, "final allows one-edit fuzzy match")
        }

        check("voice.wake respects custom phrase lists") {
            let matcher = WakePhraseMatcher(phrases: ["computer awake", "hey mac"])
            try expectEqual(matcher.match(partial: "computer awake do things", isFinal: false, silenceMs: 0), .addressed(remainder: "do things"), "custom phrase")
            try expectEqual(matcher.match(partial: "hey mac computer awake", isFinal: true, silenceMs: 0), .addressed(remainder: "computer awake"), "longest phrase first")
            let empty = WakePhraseMatcher(phrases: [])
            try expectEqual(empty.match(partial: "hey mac", isFinal: true, silenceMs: 500), .notAddressed, "no phrases never wake")
        }
    }

    // MARK: - Echo guard

    @MainActor
    private static func registerEchoGuardChecks() {
        check("voice.echo guard allows barge-in when idle and tracks playback decay") {
            var guardState = EchoGuard()
            try expect(guardState.bargeInAllowed(micLevel: 0, nowMs: 0), "idle mic is allowed when nothing plays")
            try expect(!guardState.isPlayingBack(at: 0), "nothing playing yet")
            guardState.notePlayback(level: 0.8, at: 0)
            try expect(guardState.isPlayingBack(at: 0), "playing back")
            try expectClose(guardState.playbackLevel(at: 0), 0.8, 0.0001, "level at note time")
            try expectClose(guardState.playbackLevel(at: 250), 0.8 * Float(exp(-1.0)), 0.001, "decays by e over 250 ms")
            try expect(guardState.isPlayingBack(at: 500), "still playing after 500 ms")
            try expect(!guardState.isPlayingBack(at: 2000), "decayed to silence after 2 s")
            try expect(guardState.bargeInAllowed(micLevel: 0.02, nowMs: 2000), "quiet mic is fine once playback decayed")
            guardState.reset()
            try expect(!guardState.isPlayingBack(at: 2000), "reset clears playback")
        }

        check("voice.echo guard rejects speaker echo and accepts louder speech") {
            var guardState = EchoGuard()
            let playback: Float = 0.6
            let echoMic: Float = 0.3   // leak of 0.5
            for _ in 0..<30 {
                guardState.observe(micLevel: echoMic, playbackLevel: playback, nowMs: 0)
            }
            try expectClose(guardState.estimator.leak, 0.5, 0.02, "leak adapts toward mic/playback")
            try expect(!guardState.bargeInAllowed(micLevel: echoMic, nowMs: 0), "echo equal to the estimate is rejected")
            try expect(!guardState.bargeInAllowed(micLevel: 0.4, nowMs: 0), "below max(floor, 1.5 x echo) is rejected")
            try expect(guardState.bargeInAllowed(micLevel: 0.47, nowMs: 0), "clearly louder than 1.5 x echo is allowed")
            try expect(guardState.bargeInAllowed(micLevel: 0.9, nowMs: 0), "loud speech is allowed")

            // Near-end speech must not teach the estimator that speech is echo.
            for _ in 0..<30 {
                guardState.observe(micLevel: 0.9, playbackLevel: playback, nowMs: 0)
            }
            try expectClose(guardState.estimator.leak, 0.5, 0.02, "speech louder than playback does not raise leak")
            try expect(!guardState.bargeInAllowed(micLevel: echoMic, nowMs: 0), "echo is still rejected after speech")
        }

        check("voice.echo guard keeps a floor and a margin at low playback") {
            var guardState = EchoGuard()
            guardState.observe(micLevel: 0.012, playbackLevel: 0.1, nowMs: 0)
            try expect(guardState.isPlayingBack(at: 0), "quiet playback still counts as playing")
            try expect(!guardState.bargeInAllowed(micLevel: 0.08, nowMs: 0), "floor applies when 1.5 x echo is smaller")
            try expect(guardState.bargeInAllowed(micLevel: 0.09, nowMs: 0), "above the floor is allowed")

            var fresh = EchoGuard()
            fresh.notePlayback(level: 0.5, at: 0)
            try expect(!fresh.bargeInAllowed(micLevel: 0.09, nowMs: 0), "default leak of 0.3 gives a 0.225 threshold at 0.5 playback")
            try expect(fresh.bargeInAllowed(micLevel: 0.26, nowMs: 0), "above 1.5 x 0.3 x 0.5 is allowed")
        }

        check("voice.echo estimator adapts only from plausible echo ratios and stays in range") {
            var estimator = AdaptiveEchoEstimator(leak: 0.25, adaptationRate: 0.5, maxLeak: 0.9)
            try expectClose(estimator.estimate(playbackLevel: 0.5), 0.125, 0.0001, "estimate is leak x playback")
            try expectClose(estimator.estimate(playbackLevel: 4.0), 0.25, 0.0001, "playback is clamped to 1")
            try expectClose(estimator.estimate(playbackLevel: -1.0), 0, 0.0001, "negative playback clamps to 0")

            let initial = estimator.leak
            estimator.update(micLevel: 0.4, playbackLevel: 0.01)
            try expectClose(estimator.leak, initial, 0.0001, "playback below 0.02 is ignored")
            estimator.update(micLevel: 0.8, playbackLevel: 0.4)
            try expectClose(estimator.leak, initial, 0.0001, "ratio above 1 is speech, not echo")

            estimator.update(micLevel: 0.5, playbackLevel: 0.5)
            try expectClose(estimator.leak, 0.575, 0.001, "ratio 1.0 adapts upward by adaptationRate")
            let high = estimator.leak
            estimator.update(micLevel: 0.05, playbackLevel: 0.5)
            try expect(estimator.leak < high, "quiet mic lowers the leak")
            try expect(estimator.leak > high - 0.02, "downward adaptation is slow")

            var capped = AdaptiveEchoEstimator(leak: 0.95, adaptationRate: 1.0, maxLeak: 0.9)
            capped.update(micLevel: 1.0, playbackLevel: 0.5)
            try expect(capped.leak <= 0.9, "leak never exceeds maxLeak, got \(capped.leak)")
            try expect(capped.estimate(playbackLevel: 1.0) <= 1.0, "estimate is capped at 1")
        }
    }

    // MARK: - Steering scheduler

    @MainActor
    private static func registerSteeringChecks() {
        check("voice.steering emits on three new words with a throttle and ignores identical text") {
            var scheduler = SteeringScheduler()
            try expectEqual(scheduler.offer(partial: "open the", nowMs: 0), nil, "two words are not enough")
            try expectEqual(scheduler.offer(partial: "open the notes", nowMs: 120), "open the notes", "three words emit")
            try expectEqual(scheduler.offer(partial: "open the notes", nowMs: 200), nil, "identical text is not resent")
            try expectEqual(scheduler.offer(partial: "open the notes app", nowMs: 360), nil, "two new words inside the throttle")
            try expectEqual(scheduler.offer(partial: "open the notes app and click", nowMs: 360), nil, "three new words inside the throttle are held")
            try expectEqual(scheduler.offer(partial: "open the notes app and click", nowMs: 370), "open the notes app and click", "emits once the throttle opens")
            try expectEqual(scheduler.offer(partial: "open the notes app and click it.", nowMs: 380), nil, "punctuation inside the throttle is held")
            try expectEqual(scheduler.offer(partial: "open the notes app and click it.", nowMs: 620), "open the notes app and click it.", "punctuation emits after the throttle")
            try expectEqual(scheduler.offer(partial: "open the notes app and click it.", nowMs: 900), nil, "identical punctuated text is not resent")
            try expectEqual(scheduler.offer(partial: "open the notes app and click it. then", nowMs: 1000), nil, "one new word without punctuation")
            try expectEqual(scheduler.offer(partial: "open the notes app and click it. then wait", nowMs: 1300), nil, "two new words without punctuation")
            try expectEqual(scheduler.offer(partial: "open the notes app and click it. then wait please", nowMs: 1600), "open the notes app and click it. then wait please", "three new words emit")
        }

        check("voice.steering honors punctuation, throttle boundaries and closing quotes") {
            var scheduler = SteeringScheduler()
            try expectEqual(scheduler.offer(partial: "alpha beta gamma", nowMs: 0), "alpha beta gamma", "initial emit")
            try expectEqual(scheduler.offer(partial: "alpha beta gamma delta epsilon zeta", nowMs: 249), nil, "just under 250 ms")
            try expectEqual(scheduler.offer(partial: "alpha beta gamma delta epsilon zeta", nowMs: 250), "alpha beta gamma delta epsilon zeta", "at 250 ms")
            try expectEqual(scheduler.offer(partial: "alpha beta gamma delta epsilon zeta.", nowMs: 500), "alpha beta gamma delta epsilon zeta.", "punctuation alone triggers")
            try expectEqual(scheduler.offer(partial: "alpha beta gamma delta epsilon zeta.\"", nowMs: 800), "alpha beta gamma delta epsilon zeta.\"", "trailing quote after punctuation triggers")

            var quoted = SteeringScheduler()
            try expectEqual(quoted.offer(partial: "open \"notes.\"", nowMs: 0), "open \"notes.\"", "closing quote is seen through")
            try expectEqual(quoted.offer(partial: "open \"notes.\"", nowMs: 500), nil, "unchanged quoted text is not resent")
        }

        check("voice.steering finalize reports pending text and resets") {
            var scheduler = SteeringScheduler()
            try expectEqual(scheduler.offer(partial: "open the", nowMs: 0), nil, "too short to emit")
            try expectEqual(scheduler.finalize(), "open the", "finalize returns the pending text")
            try expectEqual(scheduler.finalize(), nil, "state is reset after finalize")

            try expectEqual(scheduler.offer(partial: "open the notes", nowMs: 10), "open the notes", "emits after reset")
            try expectEqual(scheduler.finalize(partial: "open the notes"), nil, "nothing pending when text matches the last emit")
            try expectEqual(scheduler.finalize(), nil, "finalize reset the state")

            try expectEqual(scheduler.offer(partial: "open the notes", nowMs: 20), "open the notes", "emits")
            try expectEqual(scheduler.offer(partial: "open the notes app", nowMs: 60), nil, "one new word is held")
            try expectEqual(scheduler.finalize(partial: "open the notes app"), "open the notes app", "finalize returns the newer text")
            try expectEqual(scheduler.finalize(), nil, "state is empty after finalize")
        }
    }

    // MARK: - Audio level

    @MainActor
    private static func registerAudioLevelChecks() {
        check("voice.audio math computes RMS and a logarithmic level") {
            try expectClose(AudioMath.rms([]), 0, 0.0001, "empty is zero")
            try expectClose(AudioMath.rms([0.5, -0.5, 0.5, -0.5]), 0.5, 0.0001, "RMS of a square wave")
            try expectClose(AudioMath.rms([Float.nan, 1.0]), 0.7071, 0.001, "non-finite samples are skipped")
            try expectClose(AudioMath.normalized(rms: 0), 0, 0.0001, "zero maps to zero")
            try expectClose(AudioMath.normalized(rms: 1), 1, 0.0001, "full scale maps to one")
            try expectClose(AudioMath.normalized(rms: 2), 1, 0.0001, "above full scale clamps")
            try expectClose(AudioMath.normalized(rms: -0.5), 0, 0.0001, "negative clamps to zero")
            try expectClose(AudioMath.normalized(rms: 0.001), 0, 0.0001, "-60 dB is the floor")
            try expectClose(AudioMath.normalized(rms: 0.01), 1.0 / 3.0, 0.001, "-40 dB")
            try expectClose(AudioMath.normalized(rms: 0.1), 2.0 / 3.0, 0.001, "-20 dB")
            try expect(AudioMath.normalized(rms: 0.001) < AudioMath.normalized(rms: 0.01)
                        && AudioMath.normalized(rms: 0.01) < AudioMath.normalized(rms: 0.1)
                        && AudioMath.normalized(rms: 0.1) < AudioMath.normalized(rms: 1),
                        "normalized level is monotonic")
        }

        check("voice.level meter attacks fast, releases slowly and resets") {
            var meter = AudioLevelMeter()
            try expectEqual(meter.push(rms: 0.1, nowMs: 0), AudioMath.normalized(rms: 0.1), "first push initializes")
            let start = meter.level
            let target = AudioMath.normalized(rms: 1.0)
            let attacked = meter.push(rms: 1.0, nowMs: 16)
            let expectedAttack = start + (target - start) * Float(1 - exp(-16.0 / 40.0))
            try expectClose(attacked, expectedAttack, 0.001, "attack smoothing is 40 ms")

            let released = meter.push(rms: 0, nowMs: 32)
            let expectedRelease = attacked + (0 - attacked) * Float(1 - exp(-16.0 / 160.0))
            try expectClose(released, expectedRelease, 0.001, "release smoothing is 160 ms")
            try expect(attacked - start > attacked - released, "the release step is smaller than the attack step for the same elapsed time")

            try expectEqual(meter.push(rms: 0, nowMs: 32), released, "zero elapsed time leaves the level unchanged")

            var settling = AudioLevelMeter()
            _ = settling.push(rms: 0.01, nowMs: 0)
            var time = 0.0
            for _ in 0..<100 {
                time += 16
                _ = settling.push(rms: 1.0, nowMs: time)
            }
            try expect(settling.level > 0.99, "sustained loud input approaches the target, got \(settling.level)")
            for _ in 0..<100 {
                time += 16
                _ = settling.push(rms: 0, nowMs: time)
            }
            try expect(settling.level < 0.01, "sustained silence decays, got \(settling.level)")
            settling.reset()
            try expectEqual(settling.level, 0, "reset clears the level")
            try expectEqual(settling.push(rms: 0.1, nowMs: 5000), AudioMath.normalized(rms: 0.1), "first push after reset initializes again")
        }
    }

    // MARK: - Instant commands

    @MainActor
    private static func registerInstantCommandChecks() {
        check("voice.commands parses stop, cancel and no-op phrases") {
            try expectEqual(InstantCommandRouter.parse("stop"), .stopListening, "stop")
            try expectEqual(InstantCommandRouter.parse("Stop listening."), .stopListening, "stop listening")
            try expectEqual(InstantCommandRouter.parse("stop listening right now"), .stopListening, "stop listening right now")
            try expectEqual(InstantCommandRouter.parse("can you stop listening"), .stopListening, "polite stop listening")
            try expectEqual(InstantCommandRouter.parse("end listening"), .stopListening, "end listening")
            try expectEqual(InstantCommandRouter.parse("cancel"), .cancel, "cancel")
            try expectEqual(InstantCommandRouter.parse("Cancel that!"), .cancel, "cancel that")
            try expectEqual(InstantCommandRouter.parse("never mind"), .cancel, "never mind")
            try expectEqual(InstantCommandRouter.parse("Forget it."), .cancel, "forget it")
            try expectEqual(InstantCommandRouter.parse("can you cancel"), .cancel, "polite cancel")
            try expectEqual(InstantCommandRouter.parse("stop it"), .cancel, "stop it cancels the turn")
            try expectEqual(InstantCommandRouter.parse("do nothing"), InstantCommand.none, "do nothing")
            try expectEqual(InstantCommandRouter.parse("Nothing."), InstantCommand.none, "nothing")
            try expect(InstantCommandRouter.parse("") == nil, "empty text is not a command")
            try expect(InstantCommandRouter.parse("   ") == nil, "whitespace is not a command")
            try expect(InstantCommandRouter.parse("stop the music") == nil, "stop the music is not a command")
        }

        check("voice.commands parses notch visibility") {
            try expectEqual(InstantCommandRouter.parse("hide the notch"), .hideNotch, "hide the notch")
            try expectEqual(InstantCommandRouter.parse("Hide the notch!"), .hideNotch, "hide with punctuation")
            try expectEqual(InstantCommandRouter.parse("please hide the notch"), .hideNotch, "polite hide")
            try expectEqual(InstantCommandRouter.parse("can you hide the notch"), .hideNotch, "question hide")
            try expectEqual(InstantCommandRouter.parse("hide my notch"), .hideNotch, "my notch")
            try expectEqual(InstantCommandRouter.parse("collapse the notch"), .hideNotch, "collapse")
            try expectEqual(InstantCommandRouter.parse("show the notch"), .showNotch, "show the notch")
            try expectEqual(InstantCommandRouter.parse("Show the notch, please."), .showNotch, "polite show")
            try expectEqual(InstantCommandRouter.parse("bring back the notch"), .showNotch, "bring back")
            try expectEqual(InstantCommandRouter.parse("open the notch"), .showNotch, "open the notch is show")
            try expect(InstantCommandRouter.parse("hide the window") == nil, "hide the window is a screen request")
        }

        check("voice.commands parses scrolling") {
            try expectEqual(InstantCommandRouter.parse("scroll up"), .scroll(direction: .up), "up")
            try expectEqual(InstantCommandRouter.parse("scroll down"), .scroll(direction: .down), "down")
            try expectEqual(InstantCommandRouter.parse("scroll left"), .scroll(direction: .left), "left")
            try expectEqual(InstantCommandRouter.parse("scroll right"), .scroll(direction: .right), "right")
            try expectEqual(InstantCommandRouter.parse("scroll up more"), .scroll(direction: .up), "up more")
            try expectEqual(InstantCommandRouter.parse("scroll down more"), .scroll(direction: .down), "down more")
            try expectEqual(InstantCommandRouter.parse("scroll more"), .scroll(direction: .down), "more continues down")
            try expectEqual(InstantCommandRouter.parse("scroll less"), .scroll(direction: .up), "less goes back up")
            try expectEqual(InstantCommandRouter.parse("scroll to the top"), .scroll(direction: .up), "to the top")
            try expectEqual(InstantCommandRouter.parse("scroll to the bottom"), .scroll(direction: .down), "to the bottom")
            try expectEqual(InstantCommandRouter.parse("scroll the page down"), .scroll(direction: .down), "the page down")
            try expectEqual(InstantCommandRouter.parse("scroll down a bit"), .scroll(direction: .down), "a bit")
            try expectEqual(InstantCommandRouter.parse("scroll back up"), .scroll(direction: .up), "back up")
            try expectEqual(InstantCommandRouter.parse("page down"), .scroll(direction: .down), "page down")
            try expectEqual(InstantCommandRouter.parse("page up"), .scroll(direction: .up), "page up")
            try expectEqual(InstantCommandRouter.parse("can you scroll down please"), .scroll(direction: .down), "polite scroll")
            try expect(InstantCommandRouter.parse("scroll") == nil, "scroll alone has no direction")
            try expect(InstantCommandRouter.parse("scroll sideways") == nil, "unknown direction")
        }

        check("voice.commands parses open app names with polite lead-ins") {
            try expectEqual(InstantCommandRouter.parse("open calculator"), .openApp("calculator"), "open calculator")
            try expectEqual(InstantCommandRouter.parse("open the calculator"), .openApp("calculator"), "open the calculator")
            try expectEqual(InstantCommandRouter.parse("can you open the calculator"), .openApp("calculator"), "can you open the calculator")
            try expectEqual(InstantCommandRouter.parse("Could you please open the calculator?"), .openApp("calculator"), "could you please")
            try expect(InstantCommandRouter.parse("would you mind opening nothing") == nil, "unknown verb")
            try expectEqual(InstantCommandRouter.parse("launch Safari"), .openApp("Safari"), "launch preserves name case")
            try expectEqual(InstantCommandRouter.parse("start the notes app"), .openApp("notes"), "start the notes app")
            try expectEqual(InstantCommandRouter.parse("open the App Store"), .openApp("App Store"), "App Store is not stripped to store")
            try expectEqual(InstantCommandRouter.parse("open the app store"), .openApp("app store"), "lowercase app store")
            try expectEqual(InstantCommandRouter.parse("open up Calculator please"), .openApp("Calculator"), "open up, please")
            try expectEqual(InstantCommandRouter.parse("open notes for me"), .openApp("notes"), "for me")
            try expectEqual(InstantCommandRouter.parse("start Activity Monitor"), .openApp("Activity Monitor"), "two-word app name")
            try expectEqual(InstantCommandRouter.parse("i want you to open the calculator"), .openApp("calculator"), "i want you to")
            try expect(InstantCommandRouter.parse("open") == nil, "open without a name")
            try expect(InstantCommandRouter.parse("open the") == nil, "open the without a name")
            try expect(InstantCommandRouter.parse("open the app") == nil, "open the app is not a name")
            try expect(InstantCommandRouter.parse("open it") == nil, "open it")
            try expect(InstantCommandRouter.parse("open the file") == nil, "open the file is an object")
        }

        check("voice.commands rejects plain requests and keeps compound requests intact") {
            try expect(InstantCommandRouter.parse("open the file and tell me what it says") == nil, "clause tail keeps it a request")
            try expectEqual(InstantCommandRouter.parseSequence("open the file and tell me what it says"), [], "sequence rejects the plain request")
            try expect(InstantCommandRouter.parse("open notes and write hello") == nil, "open + write is a request")
            try expectEqual(InstantCommandRouter.parseSequence("open notes and write hello"), [], "sequence rejects open + write")
            try expect(InstantCommandRouter.parse("open the calculator and tell me what it says") == nil, "open + tell is a request")
            try expect(InstantCommandRouter.parse("tell me what it says") == nil, "plain question")
            try expect(InstantCommandRouter.parse("what's on my screen") == nil, "plain screen question")
            try expect(InstantCommandRouter.parse("scroll down and read it to me") == nil, "scroll + read is a request")
            try expect(InstantCommandRouter.parse("stop and smell the roses") == nil, "stop + non-command is a request")
            try expect(InstantCommandRouter.parse("open the file to see what it says") == nil, "clause words inside the name")
            try expect(InstantCommandRouter.parse("hide the notch and tell me a joke") == nil, "mixed compound is not instant")
            try expectEqual(InstantCommandRouter.parseSequence("hide the notch and tell me a joke"), [], "sequence rejects mixed compound")
        }

        check("voice.commands parses sequences of recognized commands") {
            try expectEqual(InstantCommandRouter.parseSequence("stop listening and hide the notch"), [.stopListening, .hideNotch], "stop + hide")
            try expectEqual(InstantCommandRouter.parse("stop listening and hide the notch"), .stopListening, "parse returns the first of a valid sequence")
            try expectEqual(InstantCommandRouter.parseSequence("Stop listening, and hide the notch!"), [.stopListening, .hideNotch], "comma and")
            try expectEqual(InstantCommandRouter.parseSequence("open the calculator, and then stop listening"), [.openApp("calculator"), .stopListening], "comma and then")
            try expectEqual(InstantCommandRouter.parseSequence("hide the notch and open calculator"), [.hideNotch, .openApp("calculator")], "hide + open")
            try expectEqual(InstantCommandRouter.parseSequence("open the calculator and hide the notch"), [.openApp("calculator"), .hideNotch], "open + hide")
            try expectEqual(InstantCommandRouter.parseSequence("scroll down, scroll down and hide the notch"), [.scroll(direction: .down), .scroll(direction: .down), .hideNotch], "scroll twice then hide")
            try expectEqual(InstantCommandRouter.parseSequence("scroll down and scroll down"), [.scroll(direction: .down), .scroll(direction: .down)], "repeated scroll is kept")
            try expectEqual(InstantCommandRouter.parseSequence("never mind, forget it"), [.cancel, .cancel], "two cancels")
            try expectEqual(InstantCommandRouter.parseSequence("can you open the calculator and hide the notch"), [.openApp("calculator"), .hideNotch], "polite lead-in on first segment")
            try expectEqual(InstantCommandRouter.parseSequence("please stop listening, thanks"), [.stopListening], "politeness segments are dropped")
            try expectEqual(InstantCommandRouter.parseSequence("open the calculator and"), [.openApp("calculator")], "trailing connector is allowed for partials")
            try expectEqual(InstantCommandRouter.parseSequence("stop listening and tell me a joke"), [], "one unrecognized segment rejects the sequence")
            try expectEqual(InstantCommandRouter.parseSequence(""), [], "empty text has no commands")
            try expectEqual(InstantCommandRouter.parseSequence("and"), [], "a lone connector is not a command")
        }
    }

    // MARK: - Controller

    @MainActor
    private static func registerControllerChecks() {
        check("voice.controller uses one unified transcript pipeline") {
            let controller = VoiceFlowController(vadConfig: VADConfig(sampleRate: 48_000))
            var partials: [String] = []
            var finals: [String] = []
            var commands: [InstantCommand] = []
            var events: [VoiceTranscriptEvent] = []
            controller.onPartial = { partials.append($0) }
            controller.onFinal = { finals.append($0) }
            controller.onCommand = { commands.append($0) }
            controller.onTranscript = { events.append($0) }

            let samples = sineFrame(frequency: 440, amplitude: 0.15, sampleRate: 48_000, count: 960)
            for frame in 0..<11 {
                controller.processAudio(samples: samples, sampleRate: 48_000, at: Double(frame) * 20)
            }
            try expect(controller.currentLevel > 0, "capture frames update the meter")
            try expect(controller.isSpeaking, "VAD uses the capture sample rate")

            controller.processPartial("scroll down", at: 250)
            try expectEqual(partials, ["scroll down"], "partial forwarded once")
            try expectEqual(commands, [.scroll(direction: .down)], "instant command parsed by the one pipeline")
            controller.processPartial("scroll down", at: 300)
            try expectEqual(partials, ["scroll down"], "unchanged partial is deduplicated")
            controller.processFinal("Scroll down.")
            try expectEqual(commands, [.scroll(direction: .down)], "final does not repeat the command")
            try expect(finals.isEmpty, "instant commands never reach the engine")
            try expectEqual(events.filter { $0.isFinal }.count, 0, "instant commands do not emit engine finals")

            controller.processPartial("what is on my screen", at: 1_000)
            try expectEqual(partials.last, "what is on my screen", "plain request partial")
            controller.processFinal("What is on my screen?")
            try expectEqual(finals, ["What is on my screen?"], "plain request final once")
            try expectEqual(events.filter { $0.isFinal }.count, 1, "one final boundary event")
            try expectEqual(events.last?.utteranceID, events.dropLast().last?.utteranceID, "partial and final share an utterance ID")

            controller.reset()
            controller.processPartial("scroll down", at: 0)
            try expectEqual(commands.filter { $0 == .scroll(direction: .down) }.count, 2, "reset allows the same command in a new session")
            try expectEqual(controller.currentLevel, 0, "reset clears the meter")
        }

        check("voice.controller commits after silence and steers mid-sentence") {
            let controller = VoiceFlowController()
            var partials: [String] = []
            var steers: [String] = []
            var finals: [String] = []
            var commands: [InstantCommand] = []
            controller.onPartial = { partials.append($0) }
            controller.onSteer = { steers.append($0) }
            controller.onFinal = { finals.append($0) }
            controller.onCommand = { commands.append($0) }

            try expect(controller.isAwake, "always-listening is awake by default")
            controller.processPartial("what is on my screen", at: 0)
            try expectEqual(partials, ["what is on my screen"], "partial forwarded")
            try expectEqual(steers, ["what is on my screen"], "first sentence-so-far steers")
            try expectEqual(controller.lastEndpointDecision, .keepListening, "five words wait for silence")
            controller.processPartial("what is on my screen", at: 300)
            try expectEqual(finals.count, 0, "no final before base silence")
            try expectEqual(steers.count, 1, "identical partial is not steered again")
            try expectEqual(controller.lastEndpointDecision, .keepListening, "still before the hint window")
            controller.processPartial("what is on my screen", at: 320)
            try expectEqual(controller.lastEndpointDecision, .commitSoon, "hint near the threshold")
            controller.processPartial("what is on my screen", at: 450)
            try expectEqual(finals, ["what is on my screen"], "commit at base silence")
            try expectEqual(commands, [], "a question is not an instant command")
            controller.processFinal("what is on my screen")
            try expectEqual(finals.count, 1, "late final after commit is ignored")
            try expectEqual(controller.lastEndpointDecision, .keepListening, "state reset after commit")

            controller.processPartial("check the calendar for meetings", at: 1000)
            controller.processPartial("check the calendar for meetings tomorrow", at: 1300)
            controller.processPartial("check the calendar for meetings tomorrow morning please", at: 1600)
            try expectEqual(steers, ["what is on my screen", "check the calendar for meetings", "check the calendar for meetings tomorrow morning please"], "steering emits every three new words")
            try expectEqual(finals.count, 1, "steering never commits on its own")
            controller.processFinal("check the calendar for meetings tomorrow morning please")
            try expectEqual(finals.last, "check the calendar for meetings tomorrow morning please", "final is forwarded")
            try expectEqual(finals.count, 2, "one final per utterance")
        }

        check("voice.controller waits through continuation words and short utterances") {
            let controller = VoiceFlowController()
            var finals: [String] = []
            controller.onFinal = { finals.append($0) }

            controller.processPartial("show me the notes and", at: 0)
            controller.processPartial("show me the notes and", at: 1000)
            try expectEqual(finals.count, 0, "continuation word holds the turn")
            controller.processPartial("show me the notes and", at: 1300)
            try expectEqual(controller.lastEndpointDecision, .commitSoon, "continuation hint")
            controller.processPartial("show me the notes and", at: 1800)
            try expectEqual(finals, ["show me the notes and"], "continuation commits at 1800 ms")

            controller.processPartial("what time", at: 3000)
            try expectEqual(controller.lastEndpointDecision, .keepListening, "short utterance waits")
            try expectEqual(finals.count, 1, "no commit yet")
            controller.processPartial("what time", at: 3500)
            try expectEqual(controller.lastEndpointDecision, .commitSoon, "short utterance hint")
            controller.processPartial("what time", at: 3700)
            try expectEqual(finals.count, 2, "short utterance commits at 700 ms")
            try expectEqual(finals.last, "what time", "short utterance text")
        }

        check("voice.controller runs instant commands once and never sends them to the engine") {
            let controller = VoiceFlowController()
            var commands: [InstantCommand] = []
            var finals: [String] = []
            var partials: [String] = []
            controller.onCommand = { commands.append($0) }
            controller.onFinal = { finals.append($0) }
            controller.onPartial = { partials.append($0) }

            controller.processPartial("open the calculator", at: 0)
            try expectEqual(commands, [.openApp("calculator")], "instant open on the partial")
            try expectEqual(partials, ["open the calculator"], "partial is shown")
            controller.processFinal("Open the calculator.")
            try expectEqual(commands, [.openApp("calculator")], "final does not repeat the command")
            try expect(finals.isEmpty, "instant commands never reach the engine")

            controller.processPartial("stop listening and hide the notch", at: 100)
            try expectEqual(commands, [.openApp("calculator"), .stopListening, .hideNotch], "sequence emits in order")
            controller.processFinal("stop listening and hide the notch")
            try expectEqual(commands.count, 3, "final does not repeat the sequence")
            try expect(finals.isEmpty, "sequence never reaches the engine")

            controller.processFinal("scroll down and scroll down")
            try expectEqual(commands.suffix(2), [.scroll(direction: .down), .scroll(direction: .down)], "repeated command in one utterance still runs twice")

            controller.processPartial("hide the notch", at: 200)
            controller.processPartial("hide the notch and show the notch", at: 260)
            try expectEqual(commands.suffix(2), [.hideNotch, .showNotch], "incremental partial only emits the new command")

            controller.processFinal("summarize the appliance repair guide")
            try expectEqual(commands.count, 7, "a request-like sentence adds no instant command")
            try expectEqual(finals, ["summarize the appliance repair guide"], "non-command text goes to the engine")
        }

        check("voice.controller sends plain requests to the engine instead of acting locally") {
            let controller = VoiceFlowController()
            var commands: [InstantCommand] = []
            var finals: [String] = []
            controller.onCommand = { commands.append($0) }
            controller.onFinal = { finals.append($0) }

            controller.processPartial("open the file and tell me what it says", at: 0)
            try expect(commands.isEmpty, "plain request is not an instant command")
            controller.processFinal("open the file and tell me what it says")
            try expect(commands.isEmpty, "final of a plain request is not an instant command")
            try expectEqual(finals, ["open the file and tell me what it says"], "plain request is finalized for the engine")
        }

        check("voice.controller requires the wake phrase when always-listening is off") {
            let controller = VoiceFlowController(alwaysListening: false)
            var wakes = 0
            var commands: [InstantCommand] = []
            var finals: [String] = []
            var partials: [String] = []
            controller.onWake = { wakes += 1 }
            controller.onCommand = { commands.append($0) }
            controller.onFinal = { finals.append($0) }
            controller.onPartial = { partials.append($0) }

            try expect(!controller.isAwake, "wake mode starts not awake")
            controller.processPartial("hey ma", at: 0)
            try expectEqual(wakes, 0, "mid-phrase does not wake")
            try expect(partials.isEmpty, "unaddressed partial is not forwarded")
            controller.processPartial("hey mac", at: 100)
            try expectEqual(wakes, 0, "bare wake phrase waits for a pause")
            controller.processPartial("hey mac", at: 449)
            try expectEqual(wakes, 0, "349 ms of silence is not enough")
            controller.processPartial("hey mac", at: 450)
            try expectEqual(wakes, 1, "350 ms of silence wakes")
            try expect(controller.isAwake, "controller is awake after the wake phrase")
            try expect(partials.isEmpty, "bare wake phrase is not a partial")

            controller.processPartial("hey mac open calculator", at: 500)
            try expectEqual(wakes, 1, "wake fires once per utterance")
            try expectEqual(partials, ["open calculator"], "wake phrase is stripped from the partial")
            try expectEqual(commands, [.openApp("calculator")], "command after the wake phrase")
            controller.processFinal("Hey Mac, open the calculator.")
            try expectEqual(commands, [.openApp("calculator")], "final does not repeat the command")
            try expect(finals.isEmpty, "wake phrase never reaches the engine")
            try expect(!controller.isAwake, "wake is required again for the next utterance")

            controller.processFinal("open Safari")
            try expect(finals.isEmpty, "unaddressed final is ignored, even if it looks like a command")
            try expectEqual(commands, [.openApp("calculator")], "an unaddressed command never runs")
            try expectEqual(wakes, 1, "no wake for the ignored final")
            controller.processFinal("hey mac tell me a joke")
            try expectEqual(wakes, 2, "a new utterance wakes again")
            try expectEqual(finals, ["tell me a joke"], "addressed final is forwarded without the wake phrase")

            controller.processFinal("hey mac")
            try expectEqual(wakes, 3, "bare wake phrase on a final wakes")
            try expectEqual(finals.count, 1, "bare wake phrase has nothing for the engine")

            controller.setAlwaysListening(true)
            try expect(controller.isAwake, "always-listening mode is awake")
            controller.processFinal("what is on my screen")
            try expectEqual(finals.last, "what is on my screen", "no wake phrase needed in always-listening mode")
        }

        check("voice.controller forwards addressed partials after waking") {
            let controller = VoiceFlowController(alwaysListening: false)
            controller.setAlwaysListening(false)
            var wakes = 0
            var commands: [InstantCommand] = []
            var finals: [String] = []
            controller.onWake = { wakes += 1 }
            controller.onCommand = { commands.append($0) }
            controller.onFinal = { finals.append($0) }

            controller.processPartial("hey mac open calculator", at: 0)
            try expectEqual(wakes, 1, "addressed partial wakes immediately")
            try expectEqual(commands, [.openApp("calculator")], "command follows the wake phrase")

            controller.processPartial("hey mac open calculator and hide the notch", at: 300)
            try expectEqual(wakes, 1, "wake is not repeated within the utterance")
            try expectEqual(commands, [.openApp("calculator"), .hideNotch], "new trailing command is emitted")
            controller.processFinal("hey mac open calculator and hide the notch")
            try expectEqual(commands.count, 2, "final does not repeat the commands")

            controller.processPartial("hey mac what is on my screen", at: 1000)
            try expectEqual(wakes, 2, "new utterance wakes again")
            controller.processPartial("hey mac what is on my screen", at: 1300)
            try expectEqual(finals, [], "first utterance had no engine final")
            controller.processFinal("what is on my screen")
            try expectEqual(finals, ["what is on my screen"], "final without the wake phrase still belongs to the awake utterance")
        }

        check("voice.controller stays awake after a bare wake phrase and a pause") {
            let controller = VoiceFlowController(alwaysListening: false)
            var wakes = 0
            var commands: [InstantCommand] = []
            var partials: [String] = []
            controller.onWake = { wakes += 1 }
            controller.onCommand = { commands.append($0) }
            controller.onPartial = { partials.append($0) }

            controller.processPartial("hey mac", at: 0)
            controller.processPartial("hey mac", at: 450)
            try expectEqual(wakes, 1, "bare wake phrase wakes after a pause")
            // The recognizer starts a new utterance for the command without
            // repeating the wake phrase or finalizing "hey mac".
            controller.processPartial("open calculator", at: 900)
            try expectEqual(partials, ["open calculator"], "command after a paused wake is accepted")
            try expectEqual(commands, [.openApp("calculator")], "command runs")
            try expectEqual(wakes, 1, "no second wake needed")

            // Once the addressed command is done without a final, the next
            // unrelated utterance needs the wake phrase again.
            controller.processPartial("what time is it", at: 1400)
            try expectEqual(partials, ["open calculator"], "new unaddressed utterance is ignored")
            controller.processPartial("hey mac what time is it", at: 1800)
            try expectEqual(wakes, 2, "wake phrase works again")
            try expectEqual(partials, ["open calculator", "what time is it"], "addressed partial is forwarded")
        }

        check("voice.controller starts fresh when a new utterance follows without a final") {
            let controller = VoiceFlowController(alwaysListening: false)
            var wakes = 0
            var commands: [InstantCommand] = []
            var partials: [String] = []
            controller.onWake = { wakes += 1 }
            controller.onCommand = { commands.append($0) }
            controller.onPartial = { partials.append($0) }

            controller.processPartial("hey mac open calculator", at: 0)
            try expectEqual(wakes, 1, "first wake")
            try expectEqual(commands, [.openApp("calculator")], "first command")
            try expectEqual(partials, ["open calculator"], "first partial")

            // No final ever arrives. A different sentence must need the wake
            // phrase again instead of inheriting the addressed state.
            controller.processPartial("what time is it", at: 500)
            try expectEqual(partials, ["open calculator"], "a new unaddressed utterance is ignored")
            try expectEqual(wakes, 1, "new unaddressed utterance does not wake")
            controller.processPartial("hey mac what time is it", at: 900)
            try expectEqual(wakes, 2, "addressed again for the new utterance")
            try expectEqual(partials, ["open calculator", "what time is it"], "new addressed partial is forwarded")
            controller.processFinal("hey mac what time is it")
            try expectEqual(partials.count, 2, "final is not treated as a partial")
        }

        check("voice.controller handles echo, barge-in, decay and level reporting") {
            let controller = VoiceFlowController()
            var bargeIns = 0
            var levels: [Float] = []
            controller.onBargeIn = { bargeIns += 1 }
            controller.onLevel = { levels.append($0) }

            let silence = [Float](repeating: 0, count: 320)
            let echoFrame = frame(forNormalizedLevel: 0.45)   // speaker leaking at 90% of 0.5 playback
            let speechFrame = frame(forNormalizedLevel: 0.95)
            let playback: Float = 0.5
            var time = 0.0
            var frames = 0

            @MainActor func feed(_ samples: [Float], playbackLevel: Float?) {
                if let playbackLevel {
                    controller.notePlayback(level: playbackLevel, at: time)
                }
                controller.processAudio(samples: samples, sampleRate: 16000, at: time)
                time += 20
                frames += 1
            }

            // Echo at a level VAD would call speech: must not barge in.
            for _ in 0..<10 { feed(echoFrame, playbackLevel: playback) }
            try expect(controller.isSpeaking, "VAD hears the echo as voiced")
            try expectEqual(bargeIns, 0, "speaker echo must not barge in")

            // A real pause ends the echo speech while playback continues.
            for _ in 0..<25 { feed(silence, playbackLevel: playback) }
            try expect(!controller.isSpeaking, "paused speech ended")

            // Real, louder speech starts and is allowed through the guard.
            for _ in 0..<10 { feed(speechFrame, playbackLevel: playback) }
            try expectEqual(bargeIns, 1, "louder speech barges in once")
            for _ in 0..<10 { feed(speechFrame, playbackLevel: playback) }
            try expectEqual(bargeIns, 1, "continuous speech does not re-fire barge-in")

            // Pause again, then stop playback entirely so the guard re-arms.
            for _ in 0..<25 { feed(silence, playbackLevel: playback) }
            for _ in 0..<80 { feed(silence, playbackLevel: nil) }
            try expect(!controller.echoGuard.isPlayingBack(at: time), "playback decayed to silence")

            controller.notePlayback(level: playback, at: time)
            for _ in 0..<10 { feed(speechFrame, playbackLevel: playback) }
            try expectEqual(bargeIns, 2, "barge-in re-arms after playback stops")

            try expectEqual(levels.count, frames, "onLevel fires once per audio block")
            try expect(levels.allSatisfy { $0 >= 0 && $0 <= 1 && $0.isFinite }, "levels stay within 0...1")
            try expect(controller.currentLevel > 0.5, "loud speech raises the level meter, got \(controller.currentLevel)")
            try expect(controller.lastEndpointDecision == .keepListening, "audio alone does not commit text")
        }

        check("voice.controller reset clears utterance, levels and wake state") {
            let controller = VoiceFlowController(alwaysListening: false)
            var wakes = 0
            var finals: [String] = []
            controller.onWake = { wakes += 1 }
            controller.onFinal = { finals.append($0) }

            controller.processPartial("hey mac open Safari", at: 0)
            try expectEqual(wakes, 1, "woke on the partial")
            try expect(controller.isAwake, "awake while addressing")
            controller.notePlayback(level: 0.9, at: 0)
            controller.reset()
            try expect(!controller.isAwake, "reset returns to wake-required mode")
            try expect(!controller.echoGuard.isPlayingBack(at: 50), "reset clears playback tracking")
            try expectEqual(controller.currentLevel, 0, "reset clears the level")
            try expectEqual(controller.lastEndpointDecision, .keepListening, "reset clears the endpoint hint")
            controller.processFinal("open Safari")
            try expect(finals.isEmpty, "after reset the wake phrase is required again")
            controller.processPartial("hey mac tell me a joke", at: 100)
            try expectEqual(wakes, 2, "wake works again after reset")
            controller.processFinal("hey mac tell me a joke")
            try expectEqual(finals, ["tell me a joke"], "final after reset")
        }
    }

    // MARK: - Unified pipeline checks

    @MainActor
    private static func registerUnifiedPipelineChecks() {
        check("voice.unified silence commit merges late recognizer final") {
            let controller = VoiceFlowController()
            var finals: [String] = []
            var events: [VoiceTranscriptEvent] = []
            controller.onFinal = { finals.append($0) }
            controller.onTranscript = { events.append($0) }

            controller.processPartial("what time is it", at: 0)
            controller.processPartial("what time is it", at: 450)
            try expectEqual(finals, ["what time is it"], "silence endpoint commits one final")
            let partial = events.first { !$0.isFinal }
            let final = events.first { $0.isFinal }
            try expectEqual(partial?.utteranceID, final?.utteranceID, "commit keeps the utterance ID")
            try expect((final?.revision ?? 0) > (partial?.revision ?? 0), "final revision follows partial revision")
            try expectEqual(final?.stablePrefix, "what time is it", "final carries the full stable prefix")

            controller.processFinal("what time is it", at: 470)
            controller.processFinal("What time is it?", at: 490)
            controller.processFinal("what time is it please", at: 520)
            try expectEqual(finals.count, 1, "late final and its punctuation/extension are ignored")
            try expectEqual(events.filter { $0.isFinal }.count, 1, "only one final boundary emitted")

            controller.processPartial("what time is it", at: 600)
            try expectEqual(finals.count, 1, "late partial of a committed utterance is ignored")
        }

        check("voice.unified stable partial revisions suppress wild rewrites") {
            let controller = VoiceFlowController()
            var partials: [String] = []
            var events: [VoiceTranscriptEvent] = []
            controller.onPartial = { partials.append($0) }
            controller.onTranscript = { events.append($0) }

            controller.processPartial("open the settings", at: 0)
            try expectEqual(partials, ["open the settings"], "first partial emitted")
            try expectEqual(controller.partialRevision, 1, "first revision")
            try expectEqual(controller.stablePrefix, "", "first partial has no proven stable prefix")

            controller.processPartial("open the settings and save", at: 300)
            try expectEqual(partials.count, 2, "pure extension emitted")
            try expectEqual(controller.partialRevision, 2, "revision increments on emission")
            try expectEqual(controller.stablePrefix, "open the settings", "stable prefix grows with the extension")

            controller.processPartial("open the sett", at: 350)
            try expectEqual(partials.count, 2, "shrink without silence is suppressed")
            controller.processPartial("open the set", at: 400)
            try expectEqual(partials.count, 2, "repeated wild revision is still suppressed")

            controller.processPartial("open the settings again", at: 700)
            try expectEqual(partials.count, 3, "revision after a pause is emitted")
            try expectEqual(controller.partialRevision, 3, "revision counter increments")
            try expect(events.count == 3, "one event per emitted partial")
            try expect(events.allSatisfy { $0.kind == .partial }, "no final without a boundary")
        }

        check("voice.unified wake gating and side conversation") {
            let prefs = VoicePreferences(ignoreSideConversation: true)
            let controller = VoiceFlowController(
                alwaysListening: !prefs.requiresWake,
                ignoresSideConversation: prefs.ignoreSideConversation
            )
            var wakes = 0
            var partials: [String] = []
            var finals: [String] = []
            var commands: [InstantCommand] = []
            controller.onWake = { wakes += 1 }
            controller.onPartial = { partials.append($0) }
            controller.onFinal = { finals.append($0) }
            controller.onCommand = { commands.append($0) }
            try expect(!controller.isAwake, "side-conversation mode needs the wake phrase")

            controller.processPartial("what time is it", at: 0)
            try expect(partials.isEmpty, "background speech is ignored")
            controller.processFinal("open Safari", at: 100)
            try expect(commands.isEmpty && finals.isEmpty, "unaddressed final never acts")
            try expectEqual(wakes, 0, "no wake from unaddressed speech")

            controller.processPartial("hey mac open calculator", at: 200)
            try expectEqual(wakes, 1, "wake phrase opens one utterance")
            try expectEqual(controller.isAwake, true, "addressed utterance is awake")
            try expectEqual(partials, ["open calculator"], "wake phrase is removed")
            try expectEqual(commands, [.openApp("calculator")], "addressed command runs once")
            controller.processFinal("Hey Mac, open the calculator.", at: 400)
            try expectEqual(commands, [.openApp("calculator")], "final does not repeat the command")
            try expectEqual(controller.isAwake, false, "wake is required again after the final")

            controller.processPartial("what time is it", at: 500)
            try expectEqual(partials, ["open calculator"], "side conversation after wake is ignored")

            controller.processPartial("stop talking", at: 800)
            controller.processFinal("stop listening", at: 900)
            try expectEqual(commands, [.openApp("calculator"), .stopListening], "direct stop controls work without wake")
            try expectEqual(finals, [], "stop controls are not sent as requests")
        }

        check("voice.unified playback echo and direct stop during playback") {
            let controller = VoiceFlowController()
            var bargeIns = 0
            var stopSpeaking = 0
            var commands: [InstantCommand] = []
            var partials: [String] = []
            var finals: [String] = []
            controller.onBargeIn = { bargeIns += 1 }
            controller.onStopSpeaking = { stopSpeaking += 1 }
            controller.onCommand = { commands.append($0) }
            controller.onPartial = { partials.append($0) }
            controller.onFinal = { finals.append($0) }

            let silence = [Float](repeating: 0, count: 320)
            let echoFrame = frame(forNormalizedLevel: 0.45)
            let speechFrame = frame(forNormalizedLevel: 0.95)
            let playback: Float = 0.5
            var time = 0.0

            @MainActor func feed(_ samples: [Float], playbackLevel: Float?) {
                if let playbackLevel {
                    controller.notePlayback(level: playbackLevel, at: time)
                }
                controller.processAudio(samples: samples, sampleRate: 16000, at: time)
                time += 20
            }

            for _ in 0..<10 { feed(echoFrame, playbackLevel: playback) }
            try expectEqual(bargeIns, 0, "echo never barges in")
            controller.processPartial("quiet", at: time)
            controller.processFinal("stop talking", at: time + 1)
            try expectEqual(stopSpeaking, 0, "playback echo transcript cannot trigger a local action")
            try expect(partials.isEmpty && finals.isEmpty, "echo transcript is not forwarded")

            for _ in 0..<25 { feed(silence, playbackLevel: playback) }
            for _ in 0..<10 { feed(speechFrame, playbackLevel: playback) }
            try expectEqual(bargeIns, 1, "real speech over playback barges in once")
            controller.processPartial("stop talking", at: time + 20)
            try expectEqual(stopSpeaking, 1, "user stop control works after barge-in during playback")
            controller.processPartial("stop talking", at: time + 60)
            controller.processFinal("stop talking", at: time + 80)
            try expectEqual(stopSpeaking, 1, "stop-speaking fires at most once per utterance")
            try expect(commands.isEmpty && finals.isEmpty, "local stop is never sent to the engine")
        }

        check("voice.unified visible name correction feeds commands and text") {
            let controller = VoiceFlowController()
            var partials: [String] = []
            var finals: [String] = []
            var commands: [InstantCommand] = []
            controller.textCorrector = { text in
                VisibleNameCorrector.correct(text: text, visibleText: "System Settings Notes Safari")
            }
            controller.onPartial = { partials.append($0) }
            controller.onFinal = { finals.append($0) }
            controller.onCommand = { commands.append($0) }

            controller.processPartial("open nots", at: 0)
            try expectEqual(partials, ["open Notes"], "misheard word corrected to visible label casing")
            try expectEqual(commands, [.openApp("Notes")], "command carries the visible name")
            controller.processFinal("Open nots.", at: 100)
            try expectEqual(commands, [.openApp("Notes")], "final does not duplicate the command")
            try expect(finals.isEmpty, "command text never reaches the engine")

            controller.processPartial("show me system setings", at: 1_000)
            try expectEqual(partials.last, "show me System Settings", "near-match corrected in a request")
            controller.processFinal("Show me system setings", at: 1_100)
            try expectEqual(finals, ["Show me System Settings"], "final text carries the correction")
        }

        check("voice.unified direct stop returns to standby without wake") {
            let controller = VoiceFlowController(alwaysListening: false)
            var wakes = 0
            var commands: [InstantCommand] = []
            controller.onWake = { wakes += 1 }
            controller.onCommand = { commands.append($0) }

            controller.processPartial("stop listening", at: 0)
            try expectEqual(commands, [.stopListening], "stop listening bypasses wake gating once")
            try expect(!controller.isAwake, "stop listening returns to standby")
            controller.processFinal("stop listening", at: 50)
            try expectEqual(commands.filter { $0 == .stopListening }.count, 1, "late final does not repeat stop listening")

            controller.processPartial("hey mac open calculator", at: 100)
            try expectEqual(wakes, 1, "addressed after standby")
            try expect(controller.isAwake, "awake while addressed")
            try expectEqual(commands, [.stopListening, .openApp("calculator")], "command runs once after wake")
            controller.processFinal("hey mac open calculator", at: 200)
            try expectEqual(commands.count, 2, "final does not repeat the command")
            try expect(!controller.isAwake, "wake is required again")

            controller.processPartial("what time is it", at: 300)
            try expect(!controller.isAwake, "standby requires wake again")
        }
    }

    // MARK: - Helpers

    private static func expectClose(_ actual: Float, _ expected: Float, _ tolerance: Float, _ message: String) throws {
        let difference = abs(actual - expected)
        if difference > tolerance {
            throw CheckFailure("\(message): expected \(expected) ± \(tolerance), got \(actual)")
        }
    }

    private static func sineFrame(
        frequency: Double,
        amplitude: Float,
        sampleRate: Double = 16000,
        count: Int = 320
    ) -> [Float] {
        var frame = [Float](repeating: 0, count: count)
        let twoPi = 2 * Double.pi
        for index in 0..<count {
            frame[index] = amplitude * Float(sin(twoPi * frequency * Double(index) / sampleRate))
        }
        return frame
    }

    /// A sine frame whose RMS maps to `level` on `AudioMath.normalized`.
    private static func frame(forNormalizedLevel level: Float, frequency: Double = 440) -> [Float] {
        let db = Double((level - 1) * 60)
        let rms = pow(10.0, db / 20.0)
        let amplitude = Float(rms * 2.0.squareRoot())
        return sineFrame(frequency: frequency, amplitude: amplitude)
    }
}
