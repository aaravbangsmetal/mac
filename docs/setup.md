# Setup

This is the short path from a fresh checkout to a working local build. Release
signing and update feed setup live in [release](release.md) and
[updates](updates.md).

## Build and launch

```sh
scripts/check          # format, build, tests, bundle checks
scripts/dev            # build and launch dist/Mac Dev.app
```

Requirements and toolchain versions are in [README](../README.md#requirements).

## First launch and permissions

1. Launch the app with `scripts/dev` (or open `dist/Mac Dev.app`).
2. Finish onboarding. It requests Accessibility, Screen Recording, Microphone
   and Speech Recognition and links to the matching panes in System Settings.
   macOS shows those prompts; Mac never clicks a security prompt, login window
   or Touch ID prompt for you.
3. Open **Settings › Permissions** later to see live state and reopen the
   right System Settings pane. If a permission was denied, grant it in System
   Settings and return to Mac; the next read or turn uses the new state.

## Provider

Open **Settings › Brains** and choose a provider:

- an OpenAI-compatible endpoint with a key and model,
- Anthropic with a key and model, or
- **Mock** to exercise the app without an account or network.

Keys are stored in the Keychain and sent only to that provider. The engine
receives them in memory and never writes them to logs or defaults. See
[brains](brains.md) for route details.

## Talking to Mac

- **⌃⌥** (or the status item's **Start Session** / **Stop Session**) opens and
  closes a listening session.
- **Type to Mac…** in the status item menu opens a small text panel. Return
  sends; Esc or Cancel closes it. The panel uses the same localization catalog
  as the rest of the interface: **Settings › General › Interface language**.
- The notch shows the current state and asks Allow/Deny before actions in the
  asking-first list. Esc denies a confirmation; Return allows it.

## Browser extension (optional)

The browser bridge lets Mac read a compact snapshot of the active tab and act
on its elements instead of using pixels. It is optional; screen tools keep
working without it.

1. Open **Settings › Connections**.
2. Under **Load the extension**, follow the shown steps: open the browser's
   extensions page, enable Developer mode, choose **Load unpacked**, and select
   `apps/macos/BrowserExtension` from the Mac checkout. Copy the 32-character
   extension ID shown on the extension card.
3. Paste that ID into the **Extension ID** field. Use **Install bridge** to
   write the native messaging host manifest into existing
   `~/Library/Application Support` browser profile folders.
4. Reload the extension card in the browser, then run a browser request. The
   app and the browser-launched host talk over a user-only Unix socket; no
   network port is opened.

The full transport, wire protocol and capability notes are in
[browser-bridge](browser-bridge.md). The extension's own steps are in
[apps/macos/BrowserExtension/README.md](../apps/macos/BrowserExtension/README.md).

## Diagnostics and deterministic checks

- `scripts/scenarios` runs the deterministic synthetic-desktop suite through
  `mac-app-test` and prints the scenario summary table. It needs no account,
  microphone, network or personal desktop content.
- `scripts/check-strings` reports hardcoded UI literals outside the
  localization catalog.
- `scripts/check-bundle-config` verifies release update configuration rules
  with a dummy bundle.
- Record real live runs in [evidence](evidence.md) only when they are
  measured; the deterministic suite's clock is not a latency measurement.

## Updating a release build

Release bundles may embed an HTTPS appcast and update public key from
`MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY`. Development bundles never include
them. See [updates](updates.md) and [release](release.md).
