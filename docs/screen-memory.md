# Local screen memory

Local screen memory lets Mac remember short, redacted text excerpts of what was on screen so it can answer questions like "what did that error say?" later. It is an opt-in, local-only layer: nothing is captured or written until the user turns it on, and nothing ever leaves the Mac.

The implementation lives in `apps/macos/Sources/MacKit/ScreenMemory/` and its checks live in `apps/macos/Sources/MacAppTest/ScreenMemoryChecks.swift`.

## Privacy promises

- **Opt-in and off by default.** `ScreenMemorySettings.enabled` defaults to `false`. A disabled store rejects `record` with `.disabled`, creates no file and does not touch the Keychain.
- **Local only.** There is no network code in this layer. The store writes one file, `memory.enc`, inside `~/Library/Application Support/Mac/screen-memory/` (or an injected directory in checks).
- **Encrypted at rest.** Entries are serialised as JSON, sealed with AES-256-GCM using a fresh random 96-bit nonce, and written as `version (0x01) || nonce || ciphertext || tag`. The file is created with `0600` permissions via an atomic replace; the directory is created with `0700` permissions.
- **Key in the Keychain.** `KeychainScreenMemoryKeyProvider` stores a 32-byte key as a generic password: service `io.github.aaravbangsmetal.mac.screen-memory`, account `memory-key`, accessibility `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The key is created on first use and stays on this Mac. If the key cannot be loaded, the store throws `.keyUnavailable`; it never falls back to plaintext.
- **Auto-expiring.** Entries older than `retentionMinutes` are excluded from reads and removed by `purgeExpired()` (and on the next `record`). The UI presets are 15, 60 and 480 minutes, or 0 for "until cleared".
- **Bounded.** At most `maxEntries` entries are kept (default 500); the oldest are evicted first. The text excerpt of one entry is capped at 2 KiB of UTF-8, and app names and window titles at 200 characters.
- **Redacted before storage.** `ScreenMemoryRedactor` masks common secret shapes with `[redacted]` before anything is written. Redaction happens before truncation so a secret cut at the 2 KiB limit cannot leak a prefix.
- **Secure fields are never stored.** The caller passes `isSensitive: true` for secure text fields, password entry and any other sensitive context. `ScreenMemoryRecorder` returns `nil` and `ScreenMemoryStore.record` throws `.sensitiveContent`. The recorder filters sensitive reads first; the store enforces it again.
- **Clearable.** `forgetAll()` deletes `memory.enc` and clears the in-memory entries while keeping settings and the key. Turning memory off (`isEnabled = false`) also clears stored entries. `ScreenMemoryRecall.clear()` wraps `forgetAll()`.
- **Tamper-evident.** Any modification to the envelope, nonce, ciphertext or tag fails AES-GCM authentication and throws `.cryptoFailed`. A failed load exposes no partial entries.
- **Never logged.** This layer has no logging calls. Errors carry only an enum case; they never include text, titles, queries or keys.

## Limits

- Stores **text excerpts only** — no screenshots, images, audio or Accessibility element trees.
- Does not capture the screen itself. The app decides what text to offer via `ScreenMemoryRecorder` / `ScreenMemoryRecall.remember`.
- One entry: text ≤ 2048 UTF-8 bytes, app ≤ 200 characters, window title ≤ 200 characters.
- Inputs over 1 MiB of text, app or title are rejected with `.tooLarge`; an encrypted store file over 64 MiB is rejected with `.tooLarge`.
- `maxEntries` is clamped to `1...10000`.
- Redaction is best-effort pattern matching, not a guarantee. Skipping sensitive fields is the primary protection.
- Search is local, case-insensitive, token-based matching (tokens are split on whitespace and punctuation). Entries containing every token are preferred and returned newest first; otherwise entries matching some tokens are ranked by token rarity and recency.
- Recall returns at most 6 entries and 1200 characters, one compact line per entry: `[2m ago] App — Title: excerpt`.

## How it differs from logging

Logs are always on and carry only structural data: event names, IDs, timings and error codes. Screen memory is the opposite: it is opt-in, holds screen text, and exists only for the user's own recall on this Mac. Screen memory content is never fed into logs, traces, error messages or the engine protocol, and logs never feed screen memory.

## API summary

All types are in `MacKit` (`ScreenMemory/`).

### Models (`Models.swift`)

- `ScreenMemoryEntry`: `id`, `timestamp`, `app`, `windowTitle`, `text`, `isSensitive` (Codable, Equatable, Identifiable, Sendable).
- `ScreenMemorySettings`: `enabled = false`, `retentionMinutes = 60`, `maxEntries = 500`.
- `ScreenMemoryError`: `disabled`, `sensitiveContent`, `tooLarge`, `cryptoFailed`, `ioFailed`, `keyUnavailable`.
- `ScreenMemoryLimits`: shared size constants and UTF-8 truncation helper.

### Crypto (`ScreenMemoryCrypto.swift`)

- `ScreenMemoryKeyProviding`: `loadKey()`, `storeKey(_:)`, `deleteKey()`.
- `KeychainScreenMemoryKeyProvider`: production Keychain-backed provider.
- `FakeScreenMemoryKeyProvider`: in-memory provider for checks (`simulateUnavailable` injects `.keyUnavailable`; `hasKey` reports state).
- `ScreenMemoryCrypto.seal(_:key:)` / `ScreenMemoryCrypto.open(_:key:)`: AES-GCM envelope; `envelopeVersion` is `1`.

### Store (`ScreenMemoryStore.swift`)

`@MainActor final class ScreenMemoryStore`

- `init(directory:keyProvider:clock:defaults:)`: pass `defaults: nil` for in-memory-only settings (checks); production uses `UserDefaults.standard` through `ScreenMemoryStore.shared`.
- Settings: `isEnabled`, `retentionMinutes`, `maxEntries`, persisted under `mac.screenMemory.enabled`, `mac.screenMemory.retentionMinutes`, `mac.screenMemory.maxEntries`. With `defaults == nil` they are in-memory only.
- `load()`: decrypts `memory.enc` (missing file → empty; tampered → `.cryptoFailed`, no partial data).
- `record(_:) -> ScreenMemoryEntry`: requires enabled (`.disabled`), rejects `isSensitive` (`.sensitiveContent`), redacts, caps, drops expired entries, evicts to `maxEntries`, encrypts and persists atomically. Returns the stored, sanitized entry.
- `search(_:limit:) -> [ScreenMemoryEntry]`: unexpired matches, bounded, newest first within a tier.
- `recent(limit:) -> [ScreenMemoryEntry]`: newest unexpired entries.
- `forgetAll()`: deletes the file and clears memory; keeps settings and key.
- `purgeExpired()`: removes expired entries and persists.
- `stats() -> (count: Int, oldest: Date?, newest: Date?)`: counts unexpired entries.

Loading is lazy. Any key-provider failure surfaces as `.keyUnavailable`; a read error surfaces as `.ioFailed`.

### Redactor and recorder (`ScreenMemoryRedactor.swift`)

- `ScreenMemoryRedactor.redact(_:)`: masks PEM private-key blocks (including unterminated ones), `Bearer`/`Basic` authorization values, API token prefixes (`sk-`, `sk_live_`/`sk_test_`, `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`, `github_pat_`, `AIza`, `xoxb-`/`xoxp-`/`xoxa-`/`xoxr-`/`xoxs-`, `glpat-`, `AKIA`), values assigned to password/secret/token/key-like labels (quoted or unquoted), email addresses and 13–19 digit card-like runs. Replacements are `[redacted]`; redaction is idempotent and never unmasked.
- `ScreenMemoryRecorder.entry(app:title:text:isSensitive:at:) -> ScreenMemoryEntry?`: returns `nil` when `isSensitive` or when text is empty after trimming; redacts, caps sizes and builds an entry.

### Recall (`ScreenMemoryRecall.swift`)

`@MainActor final class ScreenMemoryRecall` (`init(store:)`)

- `recall(query:now:) async -> String`: returns compact lines `[2m ago] App — Title: excerpt`, at most 6 entries / 1200 characters, preserving `[redacted]`. Returns `Nothing stored...` when memory is disabled, the query has no tokens or nothing matches. Returns `Screen memory is unavailable.` if the store cannot be read.
- `remember(app:title:text:isSensitive:at:) -> ScreenMemoryEntry?`: records via the store when enabled; silently skips disabled, sensitive, empty or failed writes.
- `clear()`: calls `forgetAll()` and ignores errors.

## Integration notes

- Wire `ScreenMemoryChecks.register()` into `MacAppTest`'s `main` before `CheckRunner.shared.runAll()`. Checks use temporary directories, `FakeScreenMemoryKeyProvider`, an injected clock and a test `UserDefaults` suite; they never touch the real Keychain or Application Support.
- The app coordinator should call `ScreenMemoryRecorder.entry(...)` / `ScreenMemoryRecall.remember(...)` with the text from a successful screen read, and pass `isSensitive: true` whenever the focused element is a secure text field, the app is prompting for a password, or a caller otherwise judges the context sensitive. There is no hardcoded app list in this layer.
- Settings can bind directly to `store.isEnabled`, `store.retentionMinutes` and `store.maxEntries`; a "Forget everything" button calls `store.forgetAll()` (or `recall.clear()`).
- The engine and protocol are unchanged: recall output is ordinary text the app may use locally, and no screen-memory data is added to logs or traces.
