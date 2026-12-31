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

1. On launch the app calls `UpdaterController.shared.start()`.
2. `start()` reads `SUFeedURL` from the main bundle's Info.plist and accepts it only if it is an absolute HTTPS URL with a host. If the key is missing or invalid (development and test bundles), `start()` is a no-op: no updater is created and no misconfiguration alert appears.
3. Otherwise it creates `SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)` once and applies `automaticallyChecksForUpdates` (default `true`).
4. Sparkle asks the delegate for the feed via `feedURLString(for:)`, which returns the same validated Info.plist value. No feed URL is hardcoded in source.
5. Sparkle fetches the feed and drives its standard update UI. The delegate records:
   - `availableUpdateVersion` from `updater(_:didFindValidUpdate:)` (display version string);
   - `lastCheckedAt` and `lastError` from `updater(_:didFinishUpdateCycleFor:error:)`. `lastError` is only `"domain(code)"` (or `nil` on success) — never a URL, message or user content.
6. `checkForUpdates()` calls `controller?.checkForUpdates(nil)` only when the controller exists and `updater.canCheckForUpdates == true`. Otherwise it sets `lastCheckBlocked = true`, which the menu can surface.
7. On terminate the app calls `UpdaterController.shared.stop()`, which turns off automatic checks and releases the controller.

### Wiring in the app shell (not done in this PR)

These files belong to the app shell and scripts work, so they are listed here for the integrator:

- App delegate, on launch (after the app has finished launching):
  ```swift
  UpdaterController.shared.start()
  ```
  and on termination:
  ```swift
  UpdaterController.shared.stop()
  ```
  If the app has an automatic-updates setting, set `UpdaterController.shared.automaticallyChecksForUpdates` before `start()`.
- Menu: add **Check for Updates…** to the app menu (or status menu) whose action calls:
  ```swift
  UpdaterController.shared.checkForUpdates()
  ```
  A menu item can be enabled only when `UpdaterController.shared.feedURL != nil`; otherwise keep it disabled or hidden.
- `MacAppTest/Main.swift` must call `UpdatesChecks.register()` before `CheckRunner.shared.runAll()` so the update checks run.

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
- `ReleaseNotes.plainText(fromMarkdown:)` drops heading marks, bullet and ordered-list markers, emphasis markers and inline code ticks; turns `[label](url)` into `label`; drops images and bare-URL labels/autolinks; joins non-empty lines and bounds the result to 600 characters.

## Required Info.plist keys

The bundle script (`scripts/bundle`, owned separately) must write these keys into the release app's Info.plist. Development bundles should omit `SUFeedURL` and `SUPublicEDKey` so `UpdaterController.start()` stays off.

| Key | Type | Value |
|---|---|---|
| `SUFeedURL` | String | HTTPS URL of the published appcast. Until one exists, use `https://example.invalid/mac/appcast.xml` as the placeholder — it passes HTTPS validation but is not a real host. Never commit a private or local feed URL. |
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
2. Run `scripts/package <version> <build>` to build the universal signed and notarized `dist/Mac.app`. The release workflow supplies signing and notarization secrets, and injects `SUFeedURL`, `SUPublicEDKey` and `SUEnableAutomaticChecks` into Info.plist through `scripts/bundle`.
3. Archive the app for the update feed (zip, keeping the bundle structure and signature intact), then run `generate_appcast` to sign the archive and update `appcast.xml`.
4. Publish the archive and `appcast.xml` at the HTTPS locations in the feed, and verify the packaged app's Info.plist carries the matching `SUFeedURL` and `SUPublicEDKey`.
5. Verify a previous release offers and installs the new one through **Check for Updates…**.

Release workflow secrets and settings:

- signing certificate and its password, notarization credentials (packaging step);
- update private key (`generate_keys -x` output) as an encrypted secret, fed to `generate_appcast --ed-key-file -` on stdin;
- non-secret settings: the HTTPS feed URL and the base64 public key used for `SUFeedURL` and `SUPublicEDKey`.

## Security notes

- **HTTPS only.** `SUFeedURL` is accepted only when it is an absolute HTTPS URL with a host; download URLs must be HTTPS for remote hosts (loopback HTTP exists only for local parser tests and is still rejected by `UpdatePolicy.eligible`). No real feed URL is hardcoded; placeholders use the reserved `.invalid` domain. Do not add App Transport Security exceptions for updates.
- **EdDSA signing.** Sparkle verifies the archive's EdDSA signature against `SUPublicEDKey` before installing; a tampered archive or an unsigned item is rejected. Signing happens with `sign_update` or `generate_appcast`; the private key never goes into Info.plist or the repository.
- **Untrusted feed and notes.** `AppcastParser` refuses external entities and non-HTTPS remote URLs, errors carry stable codes only, and `ReleaseNotes.plainText` strips links and bounds length before text is shown. Errors recorded by `UpdaterController` contain only a numeric outcome code, never feed URLs, messages or release-note content.
- **Store builds.** `.mas` builds must not start Sparkle (`UpdatePolicy.updatesAllowed(for: .mas) == false`); their updates come from the store.

## Limitations

- No appcast feed is published yet. `SUFeedURL` is a placeholder (`https://example.invalid/mac/appcast.xml`), no key pair has been generated or stored, and no release workflow step signs or uploads an appcast.
- This PR only adds the updater wrapper, pure parser/policy/notes helpers and checks. The app delegate does not call `start()`/`stop()`, no **Check for Updates…** menu item exists, `MacAppTest/Main.swift` does not call `UpdatesChecks.register()`, and `scripts/bundle` does not yet write the Info.plist keys or release workflow secrets.
- `UpdaterController` leaves feed fetching, signature verification and installation to Sparkle's standard driver; `AppcastParser`, `UpdatePolicy` and `ReleaseNotes` are pure helpers ready for a custom user driver, pre-flight validation or settings UI, but are not wired into the updater flow yet.
- No custom update UI, delta updates, channels, phased rollout or settings toggle are included.
- Package resolution requires network access on first fetch; `Package.resolved` pins Sparkle 2.11.2 for reproducible builds.
