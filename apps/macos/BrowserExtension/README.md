# Mac Browser Bridge extension

A small Manifest V3 extension that lets the Mac app read a compact DOM snapshot
of the active tab and act on page elements by reference. It talks only to the
Mac app through Chrome native messaging; there is no local server and no
network code in the extension.

Every snapshot carries an opaque `tabId`, `documentId` and `snapshotId`. Actions
must include the identity they were planned against, and the content script
rechecks the element before acting. After any action the snapshot version is
bumped and old refs stop working, so the app takes a fresh snapshot. Password
and one-time-code fields are marked protected and are never read or acted on.

## Load unpacked (development)

1. Open `chrome://extensions` in a Chromium-based browser.
2. Turn on **Developer mode** (top right).
3. Choose **Load unpacked** and select this `apps/macos/BrowserExtension` folder.
4. Note the extension's 32-character ID shown on its card. The ID is needed to
   install the native messaging host manifest (see below).

After changing `content.js`, click the reload icon on the extension card and
reload any page you are testing, because content scripts for already-open tabs
keep running the old copy until the tab reloads. Reload only the top-level frame;
additional frames are not injected.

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

- `snapshot`: table identity (`tabId`, `documentId`, `snapshotId`), element list
  (refs, roles, names, values with protected values omitted, viewport rects,
  visibility, enabled, secure/protected), viewport metrics, selection and
  compact visible text.
- `click`, `focus`, `type`, `select`, `scroll`: bounded actions on the active
  tab's top-level document. Each requires `expected` with the tab, document and
  snapshot identity (and ref where applicable) and returns an observation with
  `changed`, the new `snapshotId`, `documentId` and `tabId`.
- `wait`: page-bound wait for text to appear or disappear, a URL substring or a
  stable page. Returns `satisfied`, `timed_out`, `page_changed` or `cancelled`
  with `waited_ms`.
- `status`: answered by the service worker. Reports the host, extension
  version, active tab, whether the top-level page responds with a document
  identity, and (when available) the active tab's window id and whether the
  browser reports that window as focused.

Passwords, one-time codes and other protected fields are never read or acted
on. The extension does not evaluate page text and never logs page content.
Additional frames are not injected; cross-origin iframes stay out of reach.
