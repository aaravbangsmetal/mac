# Updates

Mac's direct-download build updates itself with [Sparkle](https://github.com/sparkle-project/Sparkle) 2 (MIT-style license). The package declares:

```swift
.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.1")
```

`Package.resolved` currently pins 2.11.2. Updates live entirely in the app layer (`apps/macos/Sources/MacKit/Updates/`); the engine, protocol and safety rules are unchanged. Store builds (`InstallChannel.mas`) do not self-update.

## How it works in the app

| File | Responsibility |
|---|---|
| `Updates/UpdaterController.swift` | `@MainActor @Observable` wrapper around `SPUStandardUpdaterController` and `SPUUpdaterDelegate`. |
| `Updates/AppcastFeed.swift` | `AppcastItem`, `AppcastParser`, `DownloadURLPolicy`, `VersionOrder`: pure XML parsing and version ordering. |
| `Updates/UpdateInstallPolicy.swift` | `InstallChannel`, `UpdatePolicy`: pure rules for when to check and which feed entry is eligible. |
| `Updates/ReleaseNotes.swift` | `ReleaseNotes`: extracts a changelog section and flattens markdown to short plain text. |

Lifecycle:

1. After the single-instance check, the app delegate starts the updater in release builds whose Info.plist declares an absolute HTTPS `SUFeedURL` outside the reserved `.invalid` domain and a `SUPublicEDKey` that decodes from Base64 to 32 bytes.
2. The app shows **Check for Updates…** in the status-item menu once the updater is configured. Debug builds and bundles without the required update configuration skip startup and omit the command.
3. On startup, `UpdaterController` creates `SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)` once and applies `automaticallyChecksForUpdates` (default `true`).
4. Sparkle asks the delegate for the feed via `feedURLString(for:)`, which returns the same validated Info.plist value. No feed URL is hardcoded in source.
5. Sparkle fetches the feed and drives its standard update UI. The delegate records:
   - `availableUpdateVersion` from `updater(_:didFindValidUpdate:)` (display version string);
   - `lastCheckedAt` and `lastError` from `updater(_:didFinishUpdateCycleFor:error:)`. `lastError` is only `"domain(code)"` (or `nil` on success) — never a URL, message or user content.
6. **Check for Updates…** calls `UpdaterController.checkForUpdates()`, which calls `controller?.checkForUpdates(nil)` only when the controller exists and `updater.canCheckForUpdates == true`. Otherwise it sets `lastCheckBlocked = true`.
7. On termination the app delegate stops the updater it started. This turns off automatic checks and releases the Sparkle controller.

## Feed parsing and policy API

- `AppcastParser.parse(_ xml: Data) throws -> [AppcastItem]` parses RSS/Sparkle appcast XML with `XMLParser` (`shouldProcessNamespaces = false`, external entities disabled). Each item exposes `version` (`sparkle:version` build), `shortVersion` (`sparkle:shortVersionString`), `downloadURL` (`enclosure url`), `length`, `minSystemVersion` (`sparkle:minimumSystemVersion`) and `pubDate`.
  - Throws stable `AppcastParseError` codes with no feed content in descriptions: empty data/feed, malformed XML, missing version, missing/invalid URL, insecure URL.
  - Remote download URLs must be HTTPS. HTTP is accepted only for loopback hosts (`localhost`, `127.0.0.1`, `::1`) so local development feeds can be parsed; `UpdatePolicy.eligible` still requires HTTPS.
  - `pubDate` is parsed as RFC 822 (`EEE, d MMM yyyy HH:mm:ss Z` plus a few common fallbacks) and is `nil` when absent or unparseable.
- `VersionOrder.isNewer(_ a: String, than b: String) -> Bool` is strict (`a == b` is false). It strips `+build` metadata, compares dot-separated numeric segments by value (so `1.10.0 > 1.9.3` and `0.2.0 > 0.1.9`, without integer overflow), sorts a pre-release suffix before its release (`2.0.0 > 2.0.0-beta.1`), compares numeric pre-release identifiers numerically before alphanumeric ones, and falls back to lexical comparison otherwise.
- `UpdatePolicy.shouldCheck(now:lastCheck:interval:automaticallyChecks:)` returns `false` when automatic checks are off; `true` when there is no previous check; otherwise `now - lastCheck >= interval` (default 6 hours; future timestamps are not due).
- `UpdatePolicy.eligible(item:currentVersion:currentBuild:minimumOS:osVersion:)` requires an HTTPS download URL, a parseable `sparkle:minimumSystemVersion` (1–3 numeric parts, defaulting to `minimumOS`), an OS at least `max(minimumOS, item minimum)`, and either a newer short version (or build when no short version) or a newer build number. `minimumOS` is the app's deployment floor.
- `InstallChannel` is `.direct` or `.mas`; `UpdatePolicy.updatesAllowed(for:)` is `true` only for `.direct`.
- `ReleaseNotes.changelogSection(for:from:)` extracts the body under `## [version]`, `## version` or `## vversion` up to the next level-1/level-2 heading, trims blank edges and bounds the result to 2000 characters (cut at a line or word boundary with an ellipsis).
- `ReleaseNotes.plainText(fromMarkdown:)` drops heading marks, bullet and ordered-list markers, emphasis markers and inline code ticks; turns `[label](https://example.com)` into `label`; drops images and bare-URL labels/autolinks; joins non-empty lines and bounds the result to 600 characters.

## Required Info.plist keys

`scripts/bundle` writes these keys into the release app's `Info.plist` only when both `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` are set and valid:

- `MAC_FEED_URL` must be an absolute `https://` URL with a host and no user information or whitespace; the host may not end in `.invalid`.
- `MAC_UPDATE_PUBLIC_KEY` must be canonical Base64 that decodes to exactly 32 bytes (an EdDSA public key).
- Set both or neither. Setting only one, or either invalid value, makes `scripts/bundle` fail before changing the bundle.

`scripts/package` passes both variables through to `scripts/bundle`; the release and package-dry-run workflows supply them from the non-secret repository variables `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY`. If the variables are empty, release bundles omit the keys until a feed is published.

Development bundles must omit `SUFeedURL` and `SUPublicEDKey` so `UpdaterController.start()` stays off. `scripts/dev` and `scripts/check` clear both variables before calling `scripts/bundle`, and `scripts/check-bundle-config` verifies the dummy-bundle cases (unset, valid, and rejected inputs). Development builds never inherit release update configuration from the shell.

| Key | Type | Value |
|---|---|---|
| `SUFeedURL` | String | HTTPS URL of the published appcast. Omit this key until the feed is published. |
| `SUPublicEDKey` | String | Base64 EdDSA public key printed by Sparkle's `generate_keys`. Public, not secret. |
| `SUEnableAutomaticChecks` | Boolean | `YES`. Avoids Sparkle's second-launch permission prompt; the user's setting is still applied through `UpdaterController.automaticallyChecksForUpdates`. |

The app's `CFBundleShortVersionString` must match `sparkle:shortVersionString` in the feed and `CFBundleVersion` must be a monotonically increasing build number that matches `sparkle:version`; otherwise Sparkle will not offer the update.

Example appcast:

```xml
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Mac</title>
    <item>
      <title>Mac 1.2.0</title>
      <pubDate>Thu, 01 Jan 2026 00:00:00 +0000</pubDate>
      <enclosure
        url="https://example.invalid/mac/Mac-1.2.0.zip"
        length="12345678"
        type="application/octet-stream"
        sparkle:version="120"
        sparkle:shortVersionString="1.2.0"
        sparkle:minimumSystemVersion="26.0"
        sparkle:edSignature="BASE64_EDDSA_SIGNATURE"/>
    </item>
  </channel>
</rss>
```

## Keys

- Run Sparkle's `generate_keys` tool once on a trusted machine (it ships with Sparkle's release tools and is built from the Sparkle source). It creates an EdDSA key pair in the login keychain and prints the public key; copy that into the release configuration that fills `SUPublicEDKey`.
- For CI, export the private key with `generate_keys -x <file>` into an encrypted secret, never into the repository. Pass it to Sparkle's signing tools from stdin (`--ed-key-file -`) instead of command-line arguments so it is not visible in process listings or logs.
- The private key is a release secret. Do not print it, log it or commit it. If it leaks, rotate the key pair, ship a build signed with the old key that embeds the new public key, and update `SUPublicEDKey` in the same release.
- Signing identity and notarization credentials are separate release secrets handled by the packaging step; they are unrelated to the update key.

## Appcast generation

- Sparkle's `generate_appcast` scans a directory of update archives and release notes, signs each archive with the EdDSA private key, computes lengths and writes `appcast.xml`. Use it, or have CI generate the same XML and validate it with `AppcastParser` (the `updates` checks cover the shape).
- Every item must point at the exact signed and notarized archive at an HTTPS URL; `length` must be the exact byte size and `sparkle:version` must increase for every release. Keep older items in the feed; Sparkle picks the newest item the running app is eligible for, using `sparkle:minimumSystemVersion` when present.
- Host the feed and archives over HTTPS. Do not publish HTTP remote URLs; the parser rejects them and `UpdatePolicy.eligible` refuses them.

## Release flow

1. Bump the short version and build number; add a `## [version] - YYYY-MM-DD` section to `CHANGELOG.md` (release notes are extracted from this format).
2. Set the repository variables `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` (both, non-secret), then run `scripts/package <version> <build>` to build `dist/Mac.app`. The release workflow supplies signing and optional notarization secrets, passes both variables through the environment to `scripts/bundle`, and `scripts/bundle` injects `SUFeedURL`, `SUPublicEDKey` and `SUEnableAutomaticChecks` when they validate. Verify the packaged `Info.plist` carries the intended values.
3. Archive the app for the update feed (zip, keeping the bundle structure and signature intact), then run `generate_appcast` to sign the archive and update `appcast.xml`.
4. Publish the archive and `appcast.xml` at the HTTPS locations in the feed, and verify the packaged app's Info.plist carries the matching `SUFeedURL` and `SUPublicEDKey`.
5. Verify a previous release offers and installs the new one through **Check for Updates…**.

Release workflow secrets and settings:

- signing certificate and its password, notarization credentials (packaging step);
- update private key (`generate_keys -x` output) as an encrypted secret, fed to `generate_appcast --ed-key-file -` on stdin;
- non-secret repository variables: `MAC_FEED_URL` (HTTPS feed URL) and `MAC_UPDATE_PUBLIC_KEY` (base64 public key) used for `SUFeedURL` and `SUPublicEDKey`. Leave both unset to produce a bundle without update configuration.

## Security notes

- **HTTPS only.** `SUFeedURL` is accepted only when it is an absolute HTTPS URL with a host; download URLs must be HTTPS for remote hosts (loopback HTTP exists only for local parser tests and is still rejected by `UpdatePolicy.eligible`). No real feed URL is hardcoded; placeholders use the reserved `.invalid` domain. Do not add App Transport Security exceptions for updates.
- **EdDSA signing.** Sparkle verifies the archive's EdDSA signature against `SUPublicEDKey` before installing; a tampered archive or an unsigned item is rejected. Signing happens with `sign_update` or `generate_appcast`; the private key never goes into Info.plist or the repository.
- **Untrusted feed and notes.** `AppcastParser` refuses external entities and non-HTTPS remote URLs, errors carry stable codes only, and `ReleaseNotes.plainText` strips links and bounds length before text is shown. Errors recorded by `UpdaterController` contain only a numeric outcome code, never feed URLs, messages or release-note content.
- **Store builds.** `.mas` builds must not start Sparkle (`UpdatePolicy.updatesAllowed(for: .mas) == false`); their updates come from the store.

## Limitations

- The published appcast, release signing, notarisation, update-signing key and end-to-end upgrade rehearsal are pending owner setup. `scripts/bundle` now validates and writes the update keys when `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` are supplied, and `scripts/check-bundle-config` covers the configuration rules with a dummy bundle; this has not been verified against a real published feed or signed candidate.
- `UpdaterController` leaves feed fetching, signature verification and installation to Sparkle's standard driver; `AppcastParser`, `UpdatePolicy` and `ReleaseNotes` are pure helpers ready for a custom user driver, pre-flight validation or settings UI, but are not wired into the updater flow yet.
- No custom update UI, delta updates, channels, phased rollout or settings toggle are included.
- Package resolution requires network access on first fetch; `Package.resolved` pins Sparkle 2.11.2 for reproducible builds.
