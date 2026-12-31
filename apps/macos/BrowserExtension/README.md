# Mac Browser Bridge extension

A small Manifest V3 extension that lets the Mac app read a compact DOM snapshot
of the active tab and act on page elements by reference. It talks only to the
Mac app through Chrome native messaging; there is no local server and no
network code in the extension.

## Load unpacked (development)

1. Open `chrome://extensions` in a Chromium-based browser.
2. Turn on **Developer mode** (top right).
3. Choose **Load unpacked** and select this `apps/macos/BrowserExtension` folder.
4. Note the extension's 32-character ID shown on its card. The ID is needed to
   install the native messaging host manifest (see below).

After changing `content.js`, click the reload icon on the extension card and
reload any page you are testing, because content scripts for already-open tabs
keep running the old copy until the tab reloads.

## Native messaging host

The extension connects to the host named
`io.github.aaravbangsmetal.mac.bridge`. Chrome launches the host executable
named in the manifest (in macOS, a JSON file named
`io.github.aaravbangsmetal.mac.bridge.json` inside the browser profile's
`NativeMessagingHosts` folder) and passes messages over stdin/stdout.

The Mac app can install that manifest for you. In code:

```swift
try BrowserBridgeInstaller.install(extensionID: "<32-character-id>", executable: appExecutableURL)
```

The manifest must contain:

```json
{
    "name": "io.github.aaravbangsmetal.mac.bridge",
    "description": "Mac Browser Bridge native messaging host",
    "path": "/Applications/Mac.app/Contents/MacOS/MacApp",
    "type": "stdio",
    "allowed_origins": [
        "chrome-extension://<32-character-id>/"
    ]
}
```

The extension ID is exactly 32 characters from `a` to `p`. The installer
refuses any other value, and only writes into `NativeMessagingHosts` folders
that already exist under `~/Library/Application Support`.

## What it can do

- `snapshot`: element list (refs, roles, names, values with password values
  omitted, viewport rects, visibility), viewport metrics, selection and compact
  visible text.
- `click`, `focus`, `type`, `select`, `scroll`: small, bounded actions on the
  active tab's top-level document.
- `status`: answered locally by the service worker.

Passwords and other secure fields are never read or typed into. The extension
does not evaluate page text and never logs page content.
