# Local speech

Mac prefers speech recognition that runs on the Mac. This layer wraps Apple's on-device Speech recognizer, runs installed local model packs through a small streaming runner contract, provides pure audio helpers for a 16 kHz mono pipeline, and manages optional downloadable packs from a manifest the user controls.

Nothing here is hardcoded: model ids, names, sizes, hashes, URLs, languages and runner contracts come from a manifest file or URL, and locales come from the system.

## Components

All types live in `apps/macos/Sources/MacKit/LocalSpeech/` unless noted.

| File | Responsibility |
|---|---|
| `SpeechAudio.swift` | Pure helpers: linear resampling, RMS, float to Int16, 16-bit mono WAV, PCM16 bytes, 20 ms `AudioChunker`, bounded `AudioPreRollBuffer`. |
| `SpeechModelManifest.swift` | `SpeechModelPack`, `SpeechModelManifest`, validation and `SpeechModelManifestLoader`, including optional local runner fields. |
| `SpeechModelInstaller.swift` | `SpeechModelInstaller`, `SpeechModelDownloading`, `URLSessionModelDownloader`, `FakeModelDownloader`, `SpeechModelSha`. |
| `StreamingSpeechBackend.swift` | `StreamingSpeechBackend` protocol and `SpeechBackendErrorCode` / `SpeechBackendError`. |
| `AppleSpeechBackend.swift` | `AppleSpeechBackend` wrapping `OnDeviceSpeechRecognizer` for the streaming protocol. |
| `LocalPackSpeechBackend.swift` | Runs an installed local pack runner as a child process; PCM16 stdin, JSON-lines stdout, pre-roll, timeouts and clean termination. |
| `SpeechBackendRouter.swift` | `SpeechBackendPreference`, `SpeechBackendReason`, `SpeechBackendStatus`, `SpeechPackRuntime` and `SpeechBackendRouter`. |
| `OnDeviceSpeechRecognizer.swift` | `OnDeviceSpeechRecognizer` on `SFSpeechRecognizer`, capabilities and authorization mapping. |
| `SpeechEnginePolicy.swift` | `SpeechEngineKind`, `SpeechEnginePolicy.choose(...)` and `LocalSpeechCoordinator`. |
| `MicrophoneCapture.swift` | Small `AVAudioEngine` input tap wrapper with per-buffer RMS level. |

Related voice files live in `Voice/` and `VoiceFlow/`: `VoiceController` composes capture, backends, the voice-flow pipeline, output speech and listening preferences; `AudioInputDevices` lists CoreAudio inputs; `VoiceProfile` provides the optional speaker filter; `ActionFeedback` speaks fixed action states; `VoicePreferences` stores preferences in UserDefaults.

Checks live in `apps/macos/Sources/MacAppTest/LocalSpeechChecks.swift`, `SpeechBackendChecks.swift`, `VoiceFlowChecks.swift` and `VoiceListeningChecks.swift`, registered during `mac-app-test` startup.

## On-device Apple Speech (default)

The default backend is Apple on-device recognition. `OnDeviceSpeechRecognizer` creates requests with:

- `requiresOnDeviceRecognition = true` — audio is processed on the Mac;
- `shouldReportPartialResults = true`;
- `addsPunctuation = true`;
- `taskHint = .dictation`.

The recognizer does not own an `AVAudioEngine`. The voice layer owns capture and feeds buffers through `AppleSpeechBackend`:

```swift
let backend = AppleSpeechBackend(locale: "en-US")
try backend.start(
    locale: "en-US",
    onPartial: { text in /* live transcript */ },
    onFinal: { text in /* one final per utterance */ },
    onError: { code in /* stable code only */ }
)
backend.append(samples: samples, sampleRate: sampleRate)
backend.finish()
backend.cancel()
```

`finish()` calls `endAudio()` and waits up to `finalTimeoutSeconds` (default 3 s) for Apple's final result. If the timeout fires first, the latest partial becomes the final transcript, or `final_timeout` is reported when nothing was recognized. Errors after partials settle with the latest partial rather than dropping the words.

Error callbacks receive stable codes only: `not_authorized`, `recognizer_unavailable`, `on_device_unsupported`, `no_speech`, `recognition_failed`, `final_timeout`, `pack_unavailable`, `pack_runtime_missing`, `pack_runtime_not_executable`, `pack_unsupported_protocol`, `pack_invalid_sample_rate`, `runner_failed`, `runner_timeout`, `invalid_output`. Transcripts and audio are never logged.

`prepare(localeIdentifier:)` returns true only when a recognizer exists for the locale and reports `supportsOnDeviceRecognition`. `capabilities(localeIdentifier:)` returns the system's supported locale identifiers plus that on-device flag.

`MicrophoneCapture` installs a tap on `engine.inputNode`, starts the engine, and delivers `(AVAudioPCMBuffer, AVAudioFormat)` and a rounded RMS `level` (0...1) on the main actor. It does not request microphone permission; the voice layer does that with `AVCaptureDevice.requestAccess(for: .audio)`.

### Audio utilities

`SpeechAudio` is pure and covered by checks:

- `resample(_:from:to:)` — linear interpolation, default target 16 kHz; positions past the end clamp to the last sample.
- `rms(_:)`, `toInt16(_:)` (clamps to -1...1), `wavData(samples:sampleRate:)` (canonical 44-byte header + little-endian 16-bit PCM), `pcm16Data(_:)` (little-endian PCM bytes).
- `AudioChunker` — feed arbitrary buffer sizes, get fixed 20 ms frames (320 samples at 16 kHz) for a VAD, and `flush()` the partial tail.
- `AudioPreRollBuffer` — bounded tail of recent samples. The local pack backend keeps 300 ms and flushes it when speech energy starts, so the first word is not clipped.

## Streaming backend protocol

```swift
@MainActor
public protocol StreamingSpeechBackend: AnyObject {
    var sampleRate: Double { get }
    var locale: String { get }
    func start(
        locale: String,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) throws
    func append(samples: [Float], sampleRate: Double)
    func finish()
    func cancel()
}
```

`cancel()` stops callbacks immediately and releases resources. `VoiceController` selects a backend through `SpeechBackendRouter`, feeds mono float frames from its own `AVAudioEngine` tap, and restarts a fresh backend after each final when the session stays open.

## Speech model packs

Optional downloadable models or voices are described by a JSON manifest. The manifest is the only source of packs; it can be loaded from a local file or an HTTPS URL.

```json
{
  "schemaVersion": 1,
  "models": [
    {
      "id": "voice-small-en",
      "name": "Voice Small English",
      "version": "1.0.0",
      "language": "en-US",
      "approxBytes": 262144000,
      "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
      "downloadURL": "https://models.example.invalid/packs/voice-small-en.bin",
      "license": "MIT",
      "runtime": "command",
      "runner": "bin/runner",
      "runner_args": ["--model", "model.bin"],
      "sample_rate": 16000,
      "protocol": "jsonl"
    }
  ]
}
```

Rules enforced by `SpeechModelPack.validate()` and `SpeechModelManifest.validate()`:

- `schemaVersion` must be `1`; at most 50 models; duplicate ids (case-insensitive) are rejected.
- `id`: 1–64 characters, ASCII letters, digits, `-` and `_` only. No dots, slashes or separators, so ids are safe as directory names.
- `sha256`: exactly 64 hexadecimal characters (compared lowercase).
- `downloadURL`: `https` with a non-empty host. HTTP, including loopback, and `file:` URLs are rejected in manifests.
- `approxBytes`: `0...8 GiB`.
- `name` and `version` must be non-empty.
- A manifest or response larger than 2 MiB is rejected.

Optional local runner fields:

- `runtime`: only `"command"` is accepted. A pack without a runtime stays valid for install/verify but is never selected for streaming.
- `runner`: required with a runtime; a relative path inside the pack directory made of `A-Z a-z 0-9 . _ -` components with no `.`/`..` traversal, no leading `/` or `~`, at most 160 characters.
- `runner_args`: at most 32 arguments, each at most 256 characters with no NUL.
- `sample_rate`: 8000...96000 Hz; defaults to 16000.
- `protocol`: only `"jsonl"`; defaults to `"jsonl"`.
- Runner fields without `runtime: "command"` are rejected. `supportsStreaming` is true only for a complete runner declaration.

`SpeechModelManifestLoader.load(from:)` reads `file://` URLs directly and fetches remote URLs with `URLSession` (60 s request timeout, HTTP 2xx required). Network failures map to `SpeechModelError.downloadFailed`; invalid content maps to `SpeechModelError.invalidPack`.

## Install, verify and uninstall

`SpeechModelInstaller` is `@MainActor` and defaults to `~/Library/Application Support/Mac/SpeechModels`. On disk:

```
<base>/installed.json
<base>/<pack-id>/pack.json
<base>/<pack-id>/model.bin
```

`install(_:progress:)`:

1. Validates the pack again, rejects already-installed ids (case-insensitive) and enforces the 50-pack cap.
2. Requires free space strictly greater than `ceil(approxBytes × 1.2)`; otherwise throws `insufficientSpace` without downloading.
3. Creates a hidden temporary directory inside `<base>` and downloads there; failures map to `downloadFailed`.
4. Rejects downloads larger than 8 GiB, hashes the file with streaming SHA-256 (`SpeechModelSha`, 1 MiB chunks) and compares with the manifest digest; mismatch throws `checksumMismatch`.
5. Writes `pack.json` next to `model.bin`, then moves the temporary directory to `<base>/<id>/` in one rename.
6. Appends to `installed.json` atomically and returns the pack directory.

Any failure removes the temporary directory (and never writes an index entry). Nothing is downloaded automatically. A runnable pack needs its declared `runner` executable inside `<base>/<id>/`; the current single-file installer only downloads `model.bin`, so the runner must be shipped there by the pack distributor or provisioned separately.

Other API:

- `installed()` / `installedRecords()` — read `installed.json` (an unreadable or wrong-version index is treated as empty).
- `isInstalled(id:)` — index lookup with id validation.
- `verifyInstalled(id:)` — re-reads `pack.json`, checks it matches the index, and re-hashes `model.bin`.
- `uninstall(id:)` — validates the id, removes the pack directory and index entry; throws `notInstalled` when absent.
- `totalBytesOnDisk()` — sum of regular files under the base directory.

Downloads use the `SpeechModelDownloading` protocol. `URLSessionModelDownloader` is HTTPS-only, uses a 60 s idle timeout by default, requires a positive `Content-Length`, rejects non-2xx responses, and checks the received byte count matches `Content-Length` before moving the file. `FakeModelDownloader` writes configured bytes and optional failure in tests; checks never touch the network or the real Application Support directory.

## Running a local model pack

`LocalPackSpeechBackend` validates the pack with `SpeechPackRuntime.issue(pack:in:)` before launching anything. `SpeechPackRuntime.runnerURL` resolves the runner inside the pack directory, follows symlinks and rejects escapes.

Runner contract:

- Launched as a child `Process` with pipes: stdin is audio, stdout is JSON lines, stderr goes to the null device.
- Working directory: `<base>/<pack-id>`.
- Arguments: `runner_args` from the manifest.
- Environment adds `MAC_SPEECH_MODEL_PATH` (`<base>/<id>/model.bin`), `MAC_SPEECH_SAMPLE_RATE`, `MAC_SPEECH_LANGUAGE` and `MAC_SPEECH_PROTOCOL=jsonl`.
- Input: mono signed 16-bit little-endian PCM at the pack's `sample_rate`. Audio is resampled and written on a private serial queue, never on the main actor. The stdin descriptor has `F_SETNOSIGPIPE` set so a dead runner produces an error instead of killing the app.
- Pre-roll: until the first chunk at or above the speech threshold (0.01 RMS), audio is kept in a 300 ms `AudioPreRollBuffer`; the buffer plus the triggering chunk are flushed together so the start of the first word is not clipped.
- Output lines: `{"type":"partial","text":"…"}`, `{"type":"final","text":"…"}`, `{"type":"error","code":"…"}`. Unknown types are ignored; malformed JSON, oversized lines (64 KiB), overlong text (10,000 characters) or missing fields produce `invalid_output`. Error codes are sanitized to `[a-z0-9_]`.
- Limits/timeouts: 5 s startup timeout with no output (`runner_timeout`), 3 s finish timeout (`final_timeout`; the last partial is used as final if one arrived), 64 KiB line cap, 10,000 character transcript cap.
- Cleanup: final, error, timeout or `cancel()` stops timers, removes the stdout handler, closes stdin, sends SIGTERM and escalates to SIGKILL after 250 ms if needed. No callbacks fire after `cancel()`.

Corrupt or non-runnable packs never launch: missing runner (`pack_runtime_missing`), non-executable runner (`pack_runtime_not_executable`), unsupported protocol (`pack_unsupported_protocol`) and invalid sample rate (`pack_invalid_sample_rate`).

## Backend selection and status

`SpeechBackendRouter` selects the backend from a preference:

- `automatic` (default): Apple on-device when available, otherwise the first compatible installed pack whose runtime validates, otherwise unavailable with a reason.
- `appleOnDevice`: Apple only; never silently switches to a pack.
- `modelPack`: a compatible runnable pack only; never silently switches to Apple.

`SpeechBackendReason` values: `apple_on_device_unavailable`, `no_compatible_pack`, `pack_runtime_missing`, `pack_runtime_not_executable`, `pack_unsupported_protocol`, `pack_invalid_sample_rate`, `unavailable`.

`SpeechBackendStatus` reports four separate facts so Settings never presents files as a running engine:

- `installedPackIDs` — packs in `installed.json`;
- `compatiblePackIDs` — installed packs matching the locale;
- `loadedBackend` — what the selection can start now;
- `activeBackend` — what is producing transcripts for the open session;
- `reason` — the latest selection or fallback reason.

`VoiceController` requests Microphone permission for every backend and Speech Recognition permission only when Apple on-device is actually selected. If a running local pack fails and the preference is Automatic with Apple available, `VoiceController` tears the pack down, records the visible reason in `lastBackendIssue` / status and starts Apple on-device; it never loops back to the failed pack. Removing a pack takes effect on the next restart/selection.

The older `SpeechEnginePolicy` and `LocalSpeechCoordinator` remain for the pure policy checks and network opt-in rules: `SpeechEnginePolicy.choose(policy:requestedOnDeviceOnly:hasModelPack:appleOnDeviceAvailable:)` prefers on-device, then a pack, then explicitly allowed network; `LocalSpeechCoordinator` composes policy, installer and `OnDeviceSpeechRecognizer` without touching the microphone. Live voice never uses Apple's network engine.

## Voice decisions, wake and listening controls

One pipeline owns each decision:

- `VoiceFlowController` (Swift) owns audio framing, VAD, echo guard, wake state, stable partial revisions, endpoint candidates, instant-command parsing, visible-name correction and direct stop controls.
- The engine (Zig) owns intent, action authorization and turn replacement. Transcript events carry `utterance_id`, `revision`, `stable_prefix` and `final` as additive fields on `user.partial` / `user.final` (`VoiceRouting.partialMessage` / `finalMessage` build them; `VoiceTranscriptGate` is a defensive revision/final gate).
- `StreamingSpeechBackend` produces text only; it never acts.

Behaviour:

- **Stable revisions:** partials are emitted on first text, pure extension, stable-prefix growth, or a change after 220 ms of quiet. Wild shrinks/rewrites are suppressed; `revision` counts emitted events only.
- **Silence commit + late final:** the silence endpoint emits one final boundary; a later recognizer final of the same utterance (same text, punctuation, extension or tail variant) is ignored. A new speech onset clears the committed state so a repeated identical phrase is treated as a new utterance.
- **Wake mode:** “Require wake phrase” and “Only respond when addressed” require the wake phrase before a request; the wake phrase is stripped from the text. A bare wake phrase wakes after a pause. Explicit stop controls and stop-listening work without the wake phrase. `onStopListening` lets the coordinator end the session; otherwise `onCommand(.stopListening)` is used.
- **Direct stop controls:** “stop talking”, “stop speaking”, “quiet”, “be quiet”, “shush”, “hush”, “silence”, etc. call `onStopSpeaking` without the engine. Stop phrases bypass wake gating but are still echo-gated: transcripts produced while speaker playback is active and no human barge-in occurred are ignored, so replaying Mac's own answer cannot trigger a command. After a confirmed barge-in, direct stop works during playback.
- **Visible-name correction:** `VoiceController.visibleTextProvider` optionally supplies on-screen titles/OCR text; `VisibleNameCorrector.correct` fixes whole words of four or more letters within two edits to a unique visible spelling and preserves its casing. It is a no-op without a provider and never logs text.
- **Microphone selection:** `AudioInputDevices.list()` enumerates CoreAudio input devices; the selected UID is stored in `mac.inputDeviceUID` and applied to `AVAudioEngine.inputNode.audioUnit` (`kAudioOutputUnitProperty_CurrentDevice`) before the tap starts. Unknown devices fall back to the system default with `audioDeviceFallback = true`. Changing devices restarts capture once and discards the in-progress utterance so a final cannot be duplicated.
- **Action feedback:** `ActionFeedback.shared.announce(...)` speaks one of three fixed localized words (Done, Failed, Stopped) when `mac.actionFeedback` is enabled; off by default, never speaks user or screen text.
- **Optional speaker filter:** `VoiceProfileEnroller` records a few seconds, extracts deterministic 12-value spectral/energy features, and stores only the averaged vector in `~/Library/Application Support/Mac/voice-profile.json`; raw audio is never written. `SpeakerFilter.score` compares new audio with the profile. Preferences: `mac.speakerFilterEnabled`. It is a convenience hint only, never permission to approve an action, and is not wired into action authorization.

Listening preferences live in UserDefaults: `mac.inputDeviceUID`, `mac.requireWakePhrase`, `mac.ignoreSideConversation`, `mac.speechEnginePreference` (`automatic`, `appleOnDevice`, `modelPack`), `mac.actionFeedback`, `mac.speakerFilterEnabled`. `VoiceSettingsPane` exposes all of them with localized labels in eight languages.

## Privacy

- On-device recognition keeps audio on the Mac. Live voice never chooses Apple's network engine. Local pack audio goes only to the local child process on the same Mac.
- No audio, partial transcript, final transcript, or error description is logged or printed. Error callbacks carry stable codes only.
- Model packs are downloaded only from HTTPS URLs with a valid host, limited to 8 GiB, and installed only after matching the manifest's SHA-256.
- The installer never runs downloaded files and never fetches manifests or models on its own; a runner is only executed when the user selects a streaming pack explicitly (or Automatic falls back to one).
- Speaker profiles contain numeric features only; `SpeakerProfileStore.forget()` removes the file.
- Action feedback speaks only fixed localized state words.

## Limitations

- The single-file pack installer downloads `model.bin` only; a pack's declared runner executable must be provisioned inside its pack directory by the pack distributor or separately. Manifests therefore cannot install arbitrary executables through the model download path alone.
- Only the `jsonl` runner wire protocol exists; there is no in-process inference library in this layer.
- Apple's on-device recognition depends on the installed OS, locale, and system-managed speech assets; `supportsOnDeviceRecognition` is the authority. If it is false, Automatic falls back to an installed pack.
- Speech and microphone permissions are still system prompts controlled by macOS; this layer requests them through the standard APIs and never interacts with the prompts.
- `URLSessionModelDownloader` rejects responses without a positive `Content-Length` (for example chunked transfers).
- The speaker filter is advisory scoring only and is not used to gate recognition or approve actions. Thresholds are not calibrated against real voices.
- `ActionFeedback` is an API and setting; the coordinator must call it at action completion to produce feedback.
- Checks cover pure logic, manifest parsing, installer behavior with a fake downloader, policy and router decisions, deterministic shell runner fixtures (pre-roll, resampling, JSON-lines partial/final/error, malformed output, timeouts, cancel, corrupt pack rejection), authorization mapping, SHA-256 vectors, visible-name correction and speaker feature math. They do not start a microphone, request permission, contact the network, speak through the system voice or run `SFSpeechRecognizer` recognition.
