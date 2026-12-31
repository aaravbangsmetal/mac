# Local speech

Mac prefers speech recognition that runs on the Mac. This layer wraps Apple's on-device Speech recognizer, provides pure audio helpers for a 16 kHz mono pipeline, and manages optional downloadable speech model packs from a manifest the user controls.

Nothing here is hardcoded: model ids, names, sizes, hashes and URLs come from a manifest file or URL, and locales come from the system.

## Components

All types live in `apps/macos/Sources/MacKit/LocalSpeech/`.

| File | Responsibility |
|---|---|
| `SpeechAudio.swift` | Pure helpers: linear resampling, RMS, float to Int16, 16-bit mono WAV, 20 ms `AudioChunker`. |
| `SpeechModelManifest.swift` | `SpeechModelPack`, `SpeechModelManifest`, validation and `SpeechModelManifestLoader`. |
| `SpeechModelInstaller.swift` | `SpeechModelInstaller`, `SpeechModelDownloading`, `URLSessionModelDownloader`, `FakeModelDownloader`, `SpeechModelSha`. |
| `OnDeviceSpeechRecognizer.swift` | `OnDeviceSpeechRecognizer` on `SFSpeechRecognizer`, capabilities and authorization mapping. |
| `SpeechEnginePolicy.swift` | `SpeechEngineKind`, `SpeechEnginePolicy.choose(...)` and `LocalSpeechCoordinator`. |
| `MicrophoneCapture.swift` | Small `AVAudioEngine` input tap wrapper with per-buffer RMS level. |

Checks live in `apps/macos/Sources/MacAppTest/LocalSpeechChecks.swift` and register with `LocalSpeechChecks.register()` during `mac-app-test` startup.

## On-device Apple Speech (default)

The default engine is `SpeechEngineKind.appleOnDevice`. `OnDeviceSpeechRecognizer` creates requests with:

- `requiresOnDeviceRecognition = true` — audio is processed on the Mac;
- `shouldReportPartialResults = true`;
- `addsPunctuation = true`;
- `taskHint = .dictation`.

The recognizer does not own an `AVAudioEngine`. The voice layer owns capture and feeds buffers into `OnDeviceSpeechRecognizer`:

```swift
let state = await recognizer.requestAuthorization()   // Speech permission
guard state == .authorized else { return }
guard recognizer.prepare(localeIdentifier: "en-US") else { return } // exists + supportsOnDeviceRecognition

recognizer.start(
    localeIdentifier: "en-US",
    onPartial: { text in /* show live transcript */ },
    onFinal: { text in /* send user.final */ },
    onError: { code in /* show notice from code only */ }
)
// For each buffer from MicrophoneCapture:
recognizer.append(buffer: buffer)
// When the user stops speaking:
recognizer.finishAudio()
// Or to cancel silently:
recognizer.stop()
```

`finishAudio()` calls `endAudio()` and waits up to `finalTimeoutSeconds` (default 3 s) for Apple's final result. If the timeout fires first, the latest partial becomes the final transcript, or `final_timeout` is reported when nothing was recognized. Errors after partials settle with the latest partial rather than dropping the words.

Error callbacks receive a `SpeechRecognitionErrorCode` raw value only: `not_authorized`, `recognizer_unavailable`, `on_device_unsupported`, `no_speech`, `recognition_failed`, `final_timeout`. Transcripts and audio are never logged.

`prepare(localeIdentifier:)` returns true only when a recognizer exists for the locale and reports `supportsOnDeviceRecognition`. `capabilities(localeIdentifier:)` returns the system's supported locale identifiers plus that on-device flag.

`MicrophoneCapture` installs a tap on `engine.inputNode`, starts the engine, and delivers `(AVAudioPCMBuffer, AVAudioFormat)` and a rounded RMS `level` (0...1) on the main actor. It does not request microphone permission; the voice layer does that with `AVCaptureDevice.requestAccess(for: .audio)`.

### Audio utilities

`SpeechAudio` is pure and covered by checks:

- `resample(_:from:to:)` — linear interpolation, default target 16 kHz; positions past the end clamp to the last sample.
- `rms(_:)`, `toInt16(_:)` (clamps to -1...1), `wavData(samples:sampleRate:)` (canonical 44-byte header + little-endian 16-bit PCM).
- `AudioChunker` — feed arbitrary buffer sizes, get fixed 20 ms frames (320 samples at 16 kHz) for a VAD, and `flush()` the partial tail.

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
      "license": "MIT"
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

Any failure removes the temporary directory (and never writes an index entry). Nothing is downloaded automatically and nothing is executed.

Other API:

- `installed()` / `installedRecords()` — read `installed.json` (an unreadable or wrong-version index is treated as empty).
- `isInstalled(id:)` — index lookup with id validation.
- `verifyInstalled(id:)` — re-reads `pack.json`, checks it matches the index, and re-hashes `model.bin`.
- `uninstall(id:)` — validates the id, removes the pack directory and index entry; throws `notInstalled` when absent.
- `totalBytesOnDisk()` — sum of regular files under the base directory.

Downloads use the `SpeechModelDownloading` protocol. `URLSessionModelDownloader` is HTTPS-only, uses a 60 s idle timeout by default, requires a positive `Content-Length`, rejects non-2xx responses, and checks the received byte count matches `Content-Length` before moving the file. `FakeModelDownloader` writes configured bytes and optional failure in tests; checks never touch the network or the real Application Support directory.

## Engine policy

`SpeechEnginePolicy` defaults to `preferred: .appleOnDevice`, `allowNetworkFallback: false`, `locale: "en-US"`.

`SpeechEnginePolicy.choose(policy:requestedOnDeviceOnly:hasModelPack:appleOnDeviceAvailable:)` is a pure function:

- Tries the preferred engine first.
- Local fallbacks come before Apple's network engine: `.appleOnDevice` → `.modelPack` → `.appleNetwork` when on-device is preferred; `.modelPack` → `.appleOnDevice` → `.appleNetwork` when a pack is preferred.
- `.appleNetwork` is eligible only when `requestedOnDeviceOnly` is false and either `allowNetworkFallback` is true or the user explicitly preferred `.appleNetwork`.
- `requestedOnDeviceOnly` is a hard override that removes the network engine entirely.
- Returns `nil` when nothing is usable.

`SpeechEnginePolicy.matchingPack(for:in:)` picks the first installed pack whose `language` matches the locale (`en` matches `en-US`; a missing language is neutral), preferring an exact tag.

`LocalSpeechCoordinator` composes the policy, installer and recognizer. `engineAvailable()` reports whether the policy resolves to an engine; `startEngine()` chooses an engine, requests Speech authorization only when `.appleOnDevice` is actually selected, prepares the recognizer, and falls back according to policy if permission is denied. It does not touch the microphone.

### VoiceController integration

1. Keep one `LocalSpeechCoordinator` with the current `SpeechEnginePolicy`.
2. On push-to-talk, call `await coordinator.startEngine()`.
3. For `.appleOnDevice`, start `MicrophoneCapture`, forward buffers to `coordinator.recognizer.append(buffer:)`, call `finishAudio()` on key release, and use `onFinal` to send `user.final`. On `.modelPack`, look up `coordinator.installedModelPack()` and route audio through the future local inference runner; this layer only installs and verifies files.
4. For `.appleNetwork`, only proceed when policy allows it; use a network-capable `SFSpeechRecognizer` (do not set `requiresOnDeviceRecognition`).
5. Call `coordinator.recognizer.stop()` and `capture.stop()` on cancel or turn end.

## Privacy

- On-device recognition keeps audio on the Mac. `.appleNetwork` is never chosen unless `allowNetworkFallback` is on or the user explicitly picks it as preferred, and `requestedOnDeviceOnly` always blocks it.
- No audio, partial transcript, final transcript, or error description is logged or printed. Error callbacks carry stable codes only.
- Model packs are downloaded only from HTTPS URLs with a valid host, limited to 8 GiB, and installed only after matching the manifest's SHA-256.
- The installer never runs downloaded files and never fetches manifests or models on its own.

## Limitations

- This layer installs and verifies model packs but does not run inference for them. A local inference engine for `.modelPack` is separate work.
- Apple's on-device recognition depends on the installed OS, locale, and system-managed speech assets; `supportsOnDeviceRecognition` is the authority. If it is false, the policy falls back to an installed pack or (only when allowed) the network engine.
- Speech and microphone permissions are still system prompts controlled by macOS; this layer requests them through the standard APIs and never interacts with the prompts.
- `URLSessionModelDownloader` rejects responses without a positive `Content-Length` (for example chunked transfers).
- Checks cover pure logic, manifest parsing, installer behavior with a fake downloader, policy decisions, authorization mapping and SHA-256 vectors. They do not start a microphone, request permission, contact the network, or run `SFSpeechRecognizer` recognition.
