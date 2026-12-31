# Browser DOM bridge

The browser DOM bridge lets Mac read and act on the active tab of a
Chromium-based browser through a small Manifest V3 extension instead of
pixels and Accessibility. It is an optional route: pages without the
extension keep working through the normal screen tools.

The bridge has no server and no network code. The extension talks to the app
binary through browser native messaging, and the app models page content as
untrusted data.

## Components

| Path | Responsibility |
|---|---|
| `apps/macos/BrowserExtension/manifest.json` | MV3 manifest: `nativeMessaging`, `activeTab`, `scripting`, `tabs`, `<all_urls>` host permission, content script on all URLs at `document_idle` in the top frame only. |
| `apps/macos/BrowserExtension/background.js` | Service worker. Connects to native host `io.github.aaravbangsmetal.mac.bridge`, reconnects with exponential backoff (0.5 s to 30 s), forwards requests to the active tab's content script, answers `{"method":"status"}` locally. |
| `apps/macos/BrowserExtension/content.js` | Top-frame content script. Builds the DOM snapshot and runs `snapshot`, `click`, `focus`, `type`, `select`, `scroll`. |
| `apps/macos/Sources/MacKit/BrowserBridge/DOMSnapshot.swift` | `DOMRect`, `DOMElement`, `DOMSnapshot` (Codable) and `DOMFormatter`. |
| `apps/macos/Sources/MacKit/BrowserBridge/DOMCommand.swift` | `DOMCommand`, `DOMResponse`, `JSONValue`; command encoding and response parsing. |
| `apps/macos/Sources/MacKit/BrowserBridge/NativeMessaging.swift` | Native messaging wire codec: 4-byte little-endian length prefix plus UTF-8 JSON, 8 MB cap. |
| `apps/macos/Sources/MacKit/BrowserBridge/NativeMessagingHost.swift` | Stdio loop for `MacApp --native-messaging`: reads commands, calls a handler, writes responses, exits on EOF. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserBridgeInstaller.swift` | Discovers existing `NativeMessagingHosts` folders under `~/Library/Application Support` and writes/removes the host manifest. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserBridgeService.swift` | `@MainActor` app-side client: command transport, latest snapshot, formatted snapshot, tool output, host handler. |
| `apps/macos/Sources/MacAppTest/BrowserBridgeChecks.swift` | `BrowserBridgeChecks.register()` checks; no browsers or processes. |

## Architecture

```
engine tool.call
  -> app tool layer
  -> BrowserBridgeService.command(_:)            (app process, @MainActor)
  -> transport closure: (Data) async throws -> Data
  -> native host process: MacApp --native-messaging
  -> NativeMessagingCodec (4-byte LE length + JSON)
  -> browser native messaging port
  -> background.js service worker
  -> chrome.tabs.sendMessage -> content.js in the active tab (top frame)
  <- response {id, ok, result | error} on the same path back
```

The app binary is the native messaging host named in the manifest. Browsers
launch it with the caller origin as the first argument
(`chrome-extension://<id>/`); when started by hand for testing it takes
`--native-messaging`. `NativeMessagingHost.isNativeMessagingInvocation`
recognises both. `NativeMessagingHost` is the stdio half: it reads one
length-prefixed JSON command at a time from stdin, dispatches a `DOMCommand`
to its handler closure, writes one length-prefixed JSON response to stdout,
and returns cleanly on EOF. It never opens windows or touches UI.

`BrowserBridgeService` in the app process takes an injected transport
closure `(Data) async throws -> Data`. The closure carries one command JSON
object to the host channel and returns one response JSON object, so tests
exercise parsing, formatting and errors with in-memory closures and no
processes, sockets or loopback HTTP. The production transport between the
app process and the browser-launched host is the integration seam.

The extension's service worker receives command requests from the native host
on the native port, resolves them against the active tab, and posts one JSON
response object per request back over the port. It also answers `status`
locally. If the content script is missing (for example a tab open since before
the extension was installed), it injects `content.js` once with
`chrome.scripting.executeScript` and retries.

## Wire protocol

Every message is one JSON object. Chrome's native messaging transport adds
the 4-byte little-endian length prefix; `NativeMessagingCodec` reads and
writes that prefix.

Command request:

```json
{"id": 3, "method": "click", "params": {"ref": 2}}
```

| Method | Params | Result |
|---|---|---|
| `snapshot` | none | Snapshot object (below) |
| `click` | `{"ref": n}` | `{"clicked": true, "ref": n}` |
| `focus` | `{"ref": n}` | `{"focused": bool, "ref": n}` |
| `type` | `{"ref"?: n, "text": string, "replace"?: bool}` | `{"typed": true}` |
| `select` | `{"ref": n, "option": string}` | `{"selected": true}` |
| `scroll` | `{"dx": n, "dy": n}` | `{"scrollX": n, "scrollY": n}` |
| `status` | none | Answered by the service worker: `{"connected": true, "host", "version", "hasActiveTab"}` |

`type` without `ref` targets the focused editable element. For inputs and
text areas, the content script uses the native value setter (so framework
controlled fields see the change) and dispatches `input` and `change`; for
`contenteditable` it focuses, places the selection and calls
`document.execCommand("insertText", false, text)`. `replace: true` replaces
the current text; otherwise text is inserted at the caret or appended.

Response:

```json
{"id": 3, "ok": true, "result": {"clicked": true, "ref": 2}}
```

```json
{"id": 3, "ok": false, "error": {"code": "unknown_ref", "message": "Unknown element ref. Take a new snapshot first."}}
```

`DOMResponse.response(from:)` never throws: malformed lines become
`id: 0`, `ok: false`, code `malformed_response`.

Snapshot object produced by `content.js` and decoded by `DOMSnapshot`:

```json
{
  "url": "https://example.com/search",
  "title": "Example Search",
  "viewport": {"width": 1280, "height": 800, "scrollX": 0, "scrollY": 120, "dpr": 2},
  "selection": "cats",
  "elements": [
    {"ref": 1, "role": "button", "name": "Send", "rect": {"x": 10, "y": 20, "w": 80, "h": 24}, "visible": true, "disabled": false, "tag": "button", "type": "submit"},
    {"ref": 2, "role": "text field", "name": "Search", "value": "cats", "rect": {"x": 200, "y": 40, "w": 300, "h": 28}, "visible": true, "disabled": false, "tag": "input", "type": "search"},
    {"ref": 3, "role": "password field", "name": "Password", "rect": {"x": 200, "y": 80, "w": 300, "h": 28}, "visible": true, "disabled": false, "tag": "input", "type": "password", "secure": true}
  ],
  "text": "Sign in ..."
}
```

Element refs are assigned `1..N` in document order for each snapshot. A new
snapshot replaces the content script's ref map, so old refs fail with
`unknown_ref`. `DOMElement` also decodes flat `x`/`y`/`w`/`h` fields, and
`DOMSnapshot` decodes flat `viewportWidth`/`viewportHeight`/`scrollX`/
`scrollY`/`dpr` fields, when nested objects are absent.

Error codes from the extension: `bad_params`, `unknown_ref`, `stale_ref`,
`element_not_visible`, `element_disabled`, `element_not_focusable`,
`secure_field`, `unsupported_element`, `option_not_found`, `no_focus`,
`unsupported_method`, `internal_error`. From the service worker:
`no_active_tab`, `unsupported_page`, `content_unavailable`, `bad_request`,
`bridge_error`. The app adds `malformed_response` for unreadable replies.

## Snapshot formatting

`DOMFormatter.format(_:limit:textLimit:)` renders compact text for the
engine:

```
Page: Example Search — https://example.com/search
#1 button "Send" @ 10,20 80x24
#2 text field "Search" value "cats" @ 200,40 300x28
#3 password field "Password" (secure, value hidden) @ 200,80 300x28
Visible text:
Sign in ...
```

- Element lines are capped at `limit` (default 60) with a `... and N more
  elements` line.
- Visible text is capped at `textLimit` characters (default 1200).
- Names and values collapse to one line and escape quotes and backslashes.
- Any visible-text line beginning with `#` is prefixed with `\` so page text
  cannot forge an element line.
- A `secure` element never prints its value, even if a value is present.
- `hidden` and `disabled` are appended to element lines when true.

## Loading the extension

1. Open `chrome://extensions` in a Chromium-based browser.
2. Turn on **Developer mode**.
3. Choose **Load unpacked** and select `apps/macos/BrowserExtension`.
4. Copy the 32-character extension ID from the extension card.
5. Reload any tabs that were open before loading the extension.

See `apps/macos/BrowserExtension/README.md` for the short version.

## Installing the native host

The manifest is named `io.github.aaravbangsmetal.mac.bridge.json` and looks
like:

```json
{
  "name": "io.github.aaravbangsmetal.mac.bridge",
  "description": "Mac Browser Bridge native messaging host",
  "path": "/Applications/Mac.app/Contents/MacOS/MacApp",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://<32-character-extension-id>/"]
}
```

`BrowserBridgeInstaller` does not hardcode browser names. It scans
`~/Library/Application Support` two levels deep for existing directories
named `NativeMessagingHosts` (for example
`Google/Chrome/NativeMessagingHosts` or `Chromium/NativeMessagingHosts`), and
writes the manifest into every one it finds. It:

- requires the extension ID to be exactly 32 characters from `a` to `p`;
- requires an absolute, existing, executable file path;
- refuses to write if no host directory exists;
- only writes inside discovered `NativeMessagingHosts` directories, skipping
  symlinks, and never creates directories;
- removes only its own manifest on `uninstall()`.

From app code:

```swift
try BrowserBridgeInstaller.install(extensionID: id, executable: appExecutableURL)
// later
BrowserBridgeInstaller.uninstall()
```

`installedManifests()` lists what is currently written.

## Security

- **Page content is untrusted data.** The content script never evaluates page
  text, never builds code from it and never assigns `innerHTML`. The snapshot
  is data for the engine; only the local gate decides whether a tool call
  runs.
- **Refs are scoped to one snapshot.** Actions resolve against the ref map
  from the most recent snapshot in the same content script and reject missing
  or detached elements.
- **Passwords are never read or typed.** Password inputs omit their value and
  are marked `secure`; the formatter hides secure values; the `type` command
  refuses `type=password` with `secure_field` whether targeted by ref or as
  the focused element. `select` and `click` do not read values.
- **No eval, no network, no persistence.** The extension has no network code,
  stores nothing, and logs nothing. The Swift bridge never logs page content,
  message bodies or typed text.
- **No loopback server.** Messages travel over browser native messaging and
  the app's transport, not a local HTTP or TCP listener.
- **Bounded inputs and outputs.** Snapshots cap at 300 elements and 8000
  characters of text; messages cap at 8 MB; the formatter caps elements and
  text again.

## Limitations

- Chromium-based browsers with Manifest V3 native messaging only. Safari and
  Firefox use different extension and native messaging models.
- The user must install and enable the extension; unpacked extensions show a
  developer-mode warning. The extension ID is per installation and must be
  used when installing the manifest.
- Only the active tab's top-level document is read. Cross-origin iframes,
  shadow DOM internals, PDF viewers and browser-internal pages are not
  available.
- `file://` pages only work if the user turns on file URL access for the
  extension.
- There is no key press command and no screenshot; pixel and keyboard work
  stays with the screen tools.
- Native messaging only connects when the extension's service worker opens
  the port. If no browser is running or the extension is disabled, commands
  fail at the transport or with `no_active_tab`.
- Elements inside closed shadow roots or behind `content-visibility` caches
  may appear hidden or be missing.

## Integration notes

`ReadOnlyBrowserSnapshot` accepts a bounded frame from an authorized,
caller-owned stream. It accepts only a web origin and control geometry, with
no action handles. The production app has yet to attach a stream. The legacy
host handler accepts snapshot requests only, because it has no confirmation context.

What the rest of the app still needs to wire:

- **Engine catalog and gate** (separate PR touching `engine/` and
  `docs/protocol.md` first): add browser tool definitions and gate rules so
  typing into password/secure fields and activation of send/delete/submit
  controls ask first, reusing the refs from the last browser read.
- **Tool layer**: implement the browser tools with
  `BrowserBridgeService.shared`. `snapshotFormatted()` feeds the model text;
  `toToolOutput(_:)` gives the structured result; `click`, `focus`, `type`,
  `select` and `scroll` map to `DOMCommand` cases. Reject refs when the
  latest snapshot is stale.
- **App entry (`MacMain`)**: before creating any window or status item,
  check `NativeMessagingHost.isNativeMessagingInvocation(CommandLine.arguments)`.
  When true, run `NativeMessagingHost.runIfRequested(arguments:handler:)`
  with the host handler and exit; host mode must not touch UI.
- **App shell**: configure `BrowserBridgeService.shared` with the transport
  to the native host, and expose install/uninstall plus the extension ID in
  Settings or onboarding using `BrowserBridgeInstaller`.
- **Checks**: call `BrowserBridgeChecks.register()` from
  `apps/macos/Sources/MacAppTest/Main.swift` before `CheckRunner.shared.runAll()`.
