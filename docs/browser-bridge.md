# Browser DOM bridge

The browser DOM bridge lets Mac read and act on the active tab of a
Chromium-based browser through a small Manifest V3 extension instead of
pixels and Accessibility. It is an optional route: pages without the
extension keep working through the normal screen tools.

The bridge has no network code and opens no TCP or UDP port. The extension
talks to the browser-launched Mac host process through browser native
messaging; the main app process reaches that host over a user-only Unix-domain
socket in `~/Library/Application Support/Mac`. The app models page content as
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
| `apps/macos/Sources/MacKit/BrowserBridge/NativeMessagingHost.swift` | Invocation detection (`--native-messaging` or `chrome-extension://` origin) and the legacy read-only stdio loop kept for tests and manual checks. |
| `apps/macos/Sources/MacKit/BrowserBridge/BridgeFraming.swift` | App-to-host socket framing: 4-byte big-endian length prefix plus UTF-8 JSON object, 4 MB cap. |
| `apps/macos/Sources/MacKit/BrowserBridge/BridgeUnixSocket.swift` | Unix-domain socket helpers: non-blocking connections, `SO_NOSIGPIPE`, poll deadlines and framed reads/writes. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserSocketTransport.swift` | App-side transport to the host relay over `~/Library/Application Support/Mac/bridge-host.sock`; serializes commands and maps failures. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserHostRelay.swift` | Browser-launched host relay: binds the user-only socket and exchanges framed commands/replies with the extension over native messaging stdio. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserBridgeInstaller.swift` | Discovers existing `NativeMessagingHosts` folders under `~/Library/Application Support` and writes/removes the host manifest. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserBridgeService.swift` | `@MainActor` app-side client: command transport, latest snapshot, formatted snapshot, tool output. |
| `apps/macos/Sources/MacApp/MacMain.swift` | Host-mode entry runs `BrowserHostRelay` without UI; the normal app configures `BrowserBridgeService.shared` with `BrowserSocketTransport` at launch. |
| `apps/macos/Sources/MacAppTest/BrowserBridgeChecks.swift` | `BrowserBridgeChecks.register()` checks: codec, framing, socket transport, relay end-to-end with fake stdio; no browsers or external processes. |

## Architecture

```
engine tool.call
  -> app tool layer (ExtraTools)
  -> BrowserBridgeService.command(_:)            (app process, @MainActor)
  -> BrowserSocketTransport.send(_:)             (serialized, 15 s timeout)
  -> Unix domain socket:
       ~/Library/Application Support/Mac/bridge-host.sock   (mode 0600)
       4-byte big-endian length + JSON                      (4 MB cap)
  -> BrowserHostRelay                            (browser-launched host process)
  -> NativeMessagingCodec (4-byte LE length + JSON, 8 MB cap)
  -> browser native messaging port
  -> background.js service worker
  -> chrome.tabs.sendMessage -> content.js in the active tab (top frame)
  <- response {id, ok, result | error} on the same path back
```

The app binary has two roles:

- **Normal app process.** `MacMain.main()` configures
  `BrowserBridgeService.shared` with a `BrowserSocketTransport` before
  `NSApplication` starts. Browser tool calls go to the socket path above. If
  the host is not running, every command immediately fails with
  `BrowserBridgeError.transportUnavailable`, which the tool layer reports as
  `browser_bridge_unavailable`.
- **Browser-launched host process.** The browser launches the same binary as
  the native messaging host named in the manifest. It passes the caller origin
  as the first argument (`chrome-extension://<id>/`); when started by hand for
  testing it takes `--native-messaging`. `NativeMessagingHost.isNativeMessagingInvocation`
  recognises both. `MacMain` handles this before `NSApplication` exists, so
  host mode never creates windows, menus or a status item and never runs the
  single-instance guard.

In host mode, `BrowserHostRelay` creates the parent directory with mode 0700
when needed, unlinks a stale socket file, binds `bridge-host.sock` with mode
0600, and starts accepting app connections. It also installs signal handlers
for `SIGTERM` and `SIGINT` that wake and stop the relay. Only framed native
messaging messages are written to stdout; nothing else is printed there. On a
clean EOF on stdin (the extension service worker disconnected), a stop
signal, or a stream error, the relay exits its loop, closes its descriptors
and unlinks the socket if the path still refers to the socket it created.

The host relays one command at a time. It accepts repeated sequential
connections and multiple sequential commands on one persistent connection.
For each framed app request it writes one native messaging frame to stdout,
waits for the matching reply on stdin, and returns one framed response to the
app. A command whose reply does not arrive within 15 s gets a
`bridge_timeout` error; a late reply to a timed-out command is skipped by id
so it cannot be confused with the next command. An invalid app request gets
`bad_request`; malformed extension replies get `bridge_error`.

`BrowserSocketTransport` opens a fresh socket connection per command on a
private serial queue, with a 15 s deadline. Connect failures, host
disconnects and closed connections map to `transportUnavailable`; timeouts map
to `requestFailed(code: "bridge_timeout", ...)`; malformed or oversized frames
map to `invalidResponse`. It never blocks the main thread and never logs
command payloads or page content.

The extension's service worker receives command requests from the native host
on the native port, resolves them against the active tab, and posts one JSON
response object per request back over the port. It also answers `status`
locally. If the content script is missing (for example a tab open since before
the extension was installed), it injects `content.js` once with
`chrome.scripting.executeScript` and retries.

## Wire protocol

Every message is one JSON object. Chrome's native messaging transport adds the
4-byte little-endian length prefix; `NativeMessagingCodec` reads and writes
that prefix. The app-to-host Unix socket uses a separate 4-byte big-endian
length prefix; `BridgeFraming` reads and writes that prefix. Both frame one
UTF-8 JSON object and cap message size (4 MB on the socket, 8 MB on native
messaging).

Command request:

```json
{"id": 3, "method": "click", "params": {"ref": 2}}
```

`DOMCommand.jsonObject(id:)` always emits `id`, `method` and `params` (an
empty object for `snapshot`), matching what `background.js` reads. The host
relay forwards that object unchanged as the native messaging frame.

| Method | Params | Result |
|---|---|---|
| `snapshot` | none (`{}`) | Snapshot object (below) |
| `click` | `{"ref": n}` | `{"clicked": true, "ref": n}` |
| `focus` | `{"ref": n}` | `{"focused": bool, "ref": n}` |
| `type` | `{"ref"?: n, "text": string, "replace"?: bool}` | `{"typed": true}` |
| `select` | `{"ref": n, "option": string}` | `{"selected": true}` |
| `scroll` | `{"dx": n, "dy": n}` | `{"scrollX": n, "scrollY": n}` |
| `status` | none | Answered by the service worker: `{"connected": true, "host", "version", "hasActiveTab"}`. Not part of `DOMCommand`; the host relay rejects it as `bad_request`. |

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
`bridge_error`. The host relay adds `bad_request` for invalid app requests and
`bridge_timeout` when the extension does not answer in time. The transport
maps a missing host to `transportUnavailable`. The app adds
`malformed_response` for unreadable replies.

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

- Element lines are capped at `limit` (default 60) with a
  `... and N more elements` line.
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

## Installing and running the native host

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

The manifest `path` is the app's main executable. Settings › Connections
fills it from `Bundle.main.executableURL`, which is
`Contents/MacOS/MacApp` inside the bundle; a path containing spaces is fine
because it is stored as a JSON string. The browser passes the caller origin
(`chrome-extension://<32-character-extension-id>/`) as the first argument when
it launches that executable, which is how the binary recognises host mode and
how `allowed_origins` gates which extension may connect.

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

Install the extension first, copy its ID, then install the manifest from
Settings › Connections (or with `BrowserBridgeInstaller`) and reload the
extension in the browser if it was already running. When the extension's
service worker opens its native messaging port, the browser launches the host
binary; the host process binds `~/Library/Application Support/Mac/bridge-host.sock`
and the running Mac app can then reach the browser through it. No separate
helper daemon or server needs to be started: the app binary itself is both the
app and, when launched by the browser, the host.

To verify the transport by hand, run the host with `--native-messaging` and a
bridge client, or inspect the socket path and permissions; both the socket
directory and its socket are owned by the current user and are removed when
the host exits cleanly.

## Security

- **Local, user-only transport.** The host listens on a Unix-domain socket in
  `~/Library/Application Support/Mac` with mode 0600; the directory is created
  with mode 0700 when absent. Only processes running as the same user can
  connect. It is not a TCP or UDP listener and is not reachable over the
  network; there is no loopback HTTP server.
- **No logging of content.** The host relay and socket transport log nothing.
  Neither logs page content, message bodies, command parameters, typed text or
  keys; errors carry structural codes only. The extension logs nothing and
  stores nothing.
- **Page content is untrusted data.** The content script never evaluates page
  text, never builds code from it and never assigns `innerHTML`. The snapshot
  is data for the engine; the local gate in the engine decides whether a tool
  call runs before the app sees it.
- **Refs are scoped to one snapshot.** Actions resolve against the ref map
  from the most recent snapshot in the same content script and reject missing
  or detached elements.
- **Passwords are never read or typed.** Password inputs omit their value and
  are marked `secure`; the formatter hides secure values; the `type` command
  refuses `type=password` with `secure_field` whether targeted by ref or as
  the focused element. `select` and `click` do not read values.
- **No eval, no network, no persistence.** The extension has no network code,
  stores nothing, and logs nothing.
- **Bounded inputs and outputs.** Snapshots cap at 300 elements and 8000
  characters of text; socket messages cap at 4 MB; native messages cap at
  8 MB; the formatter caps elements and text again. Host command replies time
  out after 15 seconds.
- **Untrusted replies are validated.** Malformed or oversized frames are
  rejected, replies must match the request id, and errors are normalized
  before reaching the model.

## Limitations

- Chromium-based browsers with Manifest V3 native messaging only. Safari and
  Firefox use different extension and native messaging models.
- The host process is launched by the browser only when the extension's
  service worker opens its native messaging port. When no browser is running,
  the extension is disabled or unloaded, or the service worker has not
  connected yet, the socket is absent and `browser_*` tools fail with
  `browser_bridge_unavailable`. The extension reconnects with exponential
  backoff (0.5 s to 30 s) after the host exits.
- The user must install and enable the extension; unpacked extensions show a
  developer-mode warning. The extension ID is per installation and must be
  used when installing the manifest.
- Only one command is in flight at a time and each command has a 15 s
  deadline; a browser tab that never answers yields `bridge_timeout`.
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
no action handles. The production app uses the socket transport and relay
described above; the legacy read-only host handler remains for tests and
manual checks and accepts snapshot requests only.

What is wired today:

- **Engine catalog and gate** (`docs/protocol.md`): browser tool definitions
  and argument schemas exist in the engine and the gate runs before every
  `tool.call`; browser tools are currently in the allow list. Any browser-shape
  confirmation rules (for example asking before destructive controls) belong
  in `engine/src/gate.zig` and the protocol, not in the bridge.
- **Tool layer** (`apps/macos/Sources/MacKit/Tools/ExtraTools.swift`):
  `browser_snapshot`, `browser_click`, `browser_focus`, `browser_type`,
  `browser_select` and `browser_scroll` call `BrowserBridgeService.shared`;
  `snapshotFormatted()` feeds the model text and `toToolOutput(_:)` gives the
  structured result. Refs are validated as positive integers before reaching
  the bridge.
- **App entry** (`apps/macos/Sources/MacApp/MacMain.swift`): host mode runs
  `BrowserHostRelay` with no UI; normal launch configures
  `BrowserBridgeService.shared` with `BrowserSocketTransport` before starting
  `NSApplication`.
- **Settings** (`ConnectionsSettingsPane`): validates the extension ID and
  installs, removes and reports manifests through `BrowserBridgeInstaller`
  using the app's main executable path.
- **Checks** (`apps/macos/Sources/MacAppTest/BrowserBridgeChecks.swift`)
  exercise framing, socket permissions, stale-socket replacement, timeout,
  relay command/response mapping and EOF cleanup in temp directories with
  fake stdio and no browsers.
