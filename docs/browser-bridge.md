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

## Identity model

Every page observation has three opaque identifiers:

| Field | Meaning |
|---|---|
| `tabId` | The browser tab id of the active tab when the snapshot was taken. Added by `background.js`. |
| `documentId` | A random id generated when the top-frame content script loads, so every navigation or reload changes it. |
| `snapshotId` | Starts at 0 for a document; incremented by every snapshot and by every action. Refs are only valid for the snapshot that produced them. |

`browser_snapshot` returns the identity with numbered element refs. Every
action (`click`, `focus`, `type`, `select`, `scroll`) must carry
`expected: {tabId, documentId, snapshotId, ref?}`. `background.js` checks
`expected.tabId` against the active tab before messaging the page; a different
tab fails with `page_changed`. `content.js` checks `expected.documentId`
(`page_changed` when it differs), then `expected.snapshotId` (`stale_ref` when
it differs), then looks up the ref and rechecks the element immediately before
acting:

- the element must still be in the current snapshot's ref map (`unknown_ref`);
- it must be connected (`stale_ref`);
- its role and accessible name must match the snapshot (`stale_ref`);
- protected fields are refused with `protected_field`;
- disabled elements are refused with `element_disabled`;
- hidden elements are refused with `element_hidden`.

After every action the content script clears the ref map, bumps `snapshotId`
and returns an observation; old refs are rejected until a fresh snapshot is
taken. The Swift bridge records the new snapshot id from the observation, so a
second action without a new snapshot is refused before it reaches the page.

Additional frames are not supported: the content script runs only in the
top-level frame (`all_frames: false`), and `chrome.tabs.sendMessage` targets
`frameId: 0`. Cross-origin iframes need their own explicit permission and
identity design, which this bridge does not implement.

## Components

| Path | Responsibility |
|---|---|
| `apps/macos/BrowserExtension/manifest.json` | MV3 manifest: `nativeMessaging`, `activeTab`, `scripting`, `tabs`, `<all_urls>` host permission, content script on all URLs at `document_idle` in the top frame only. |
| `apps/macos/BrowserExtension/background.js` | Service worker. Connects to native host `io.github.aaravbangsmetal.mac.bridge`, reconnects with exponential backoff (0.5 s to 30 s), verifies expected tab identity, forwards requests to the active tab's top-frame content script, handles `wait` and answers `status` with active-page support. |
| `apps/macos/BrowserExtension/content.js` | Top-frame content script. Generates `documentId`, builds the DOM snapshot with `snapshotId`, checks expected identity and element state before acting, and runs `snapshot`, `click`, `focus`, `type`, `select`, `scroll`, `wait`, `status`. |
| `apps/macos/Sources/MacKit/BrowserBridge/DOMSnapshot.swift` | `DOMRect`, `DOMElement`, `DOMSnapshot` (Codable, with identity and `protected`) and `DOMFormatter`. |
| `apps/macos/Sources/MacKit/BrowserBridge/DOMCommand.swift` | `BrowserIdentity`, `BrowserExpected`, `BrowserWaitRequest`, `BrowserActionObservation`, `BrowserWaitResult`, `BrowserStatusResult`, `BrowserConnectionStatus`, `BrowserIdentityValidator`, `DOMCommand`, `DOMResponse`, `JSONValue`. |
| `apps/macos/Sources/MacKit/BrowserBridge/NativeMessaging.swift` | Native messaging wire codec: 4-byte little-endian length prefix plus UTF-8 JSON, 8 MB cap. |
| `apps/macos/Sources/MacKit/BrowserBridge/NativeMessagingHost.swift` | Invocation detection (`--native-messaging` or `chrome-extension://` origin) and the legacy read-only stdio loop kept for tests and manual checks. |
| `apps/macos/Sources/MacKit/BrowserBridge/BridgeFraming.swift` | App-to-host socket framing: 4-byte big-endian length prefix plus UTF-8 JSON object, 4 MB cap. |
| `apps/macos/Sources/MacKit/BrowserBridge/BridgeUnixSocket.swift` | Unix-domain socket helpers: non-blocking connections, `SO_NOSIGPIPE`, poll deadlines and framed reads/writes. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserSocketTransport.swift` | App-side transport to the host relay over `~/Library/Application Support/Mac/bridge-host.sock`; serializes commands and maps failures. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserHostRelay.swift` | Browser-launched host relay: binds the user-only socket and exchanges framed commands/replies with the extension over native messaging stdio. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserBridgeInstaller.swift` | Discovers existing `NativeMessagingHosts` folders under `~/Library/Application Support` and writes/removes the host manifest. |
| `apps/macos/Sources/MacKit/BrowserBridge/BrowserBridgeService.swift` | `@MainActor` app-side client: command transport, snapshot/identity state, action and wait execution, connection diagnostics, tool output. |
| `apps/macos/Sources/MacApp/MacMain.swift` | Host-mode entry runs `BrowserHostRelay` without UI; the normal app configures `BrowserBridgeService.shared` with `BrowserSocketTransport` at launch. |
| `apps/macos/Sources/MacAppTest/BrowserBridgeChecks.swift` | `BrowserBridgeChecks.register()` checks: codec, framing, socket transport, relay end-to-end with fake stdio, command/identity/observation/status helpers; no browsers or external processes. |

## Architecture

```
engine tool.call
  -> app tool layer (ExtraTools)
  -> BrowserBridgeService                       (app process, @MainActor)
       snapshots and observations update the current tab/document/snapshot
  -> BrowserSocketTransport.send(_:)            (serialized, 15 s timeout)
  -> Unix domain socket:
       ~/Library/Application Support/Mac/bridge-host.sock   (mode 0600)
       4-byte big-endian length + JSON                      (4 MB cap)
  -> BrowserHostRelay                           (browser-launched host process)
  -> NativeMessagingCodec (4-byte LE length + JSON, 8 MB cap)
  -> browser native messaging port
  -> background.js service worker
       checks expected.tabId against the active tab
  -> chrome.tabs.sendMessage (frameId 0) -> content.js in the active tab
       checks documentId, snapshotId, ref, role/name, protected, enabled, visible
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
on the native port and answers one JSON response object per request. It
resolves `snapshot` and actions against the active tab, checks `expected.tabId`
for actions, and handles `wait` and `status` itself around the content script.
If the content script is missing (for example a tab open since before the
extension was installed), it injects `content.js` once with
`chrome.scripting.executeScript` and retries.

`browser_wait` sends one bounded wait request (at most 10 s, below the 15 s
relay deadline) to the content script. The content script observes DOM
mutations and polls at a short interval for `expect_text`, `gone_text`,
`expect_url_contains` and/or a `stable_ms` window. When the document reloads
or navigates, the content script is unloaded and the service worker reports
`page_changed` with whatever identity the replacement document exposes. A
`cancelled` status is returned if the worker request is aborted. A timeout is
reported as `timed_out`, never as success.

## Wire protocol

Every message is one JSON object. Chrome's native messaging transport adds the
4-byte little-endian length prefix; `NativeMessagingCodec` reads and writes
that prefix. The app-to-host Unix socket uses a separate 4-byte big-endian
length prefix; `BridgeFraming` reads and writes that prefix. Both frame one
UTF-8 JSON object and cap message size (4 MB on the socket, 8 MB on native
messaging).

Command request:

```json
{"id": 3, "method": "click", "params": {"expected": {"tabId": 12, "documentId": "8a1c...", "snapshotId": 2, "ref": 4}}}
```

`DOMCommand.jsonObject(id:)` always emits `id`, `method` and `params` (an
empty object for `snapshot`/`status`), matching what `background.js` reads.
The host relay forwards that object unchanged as the native messaging frame.

| Method | Params | Result |
|---|---|---|
| `snapshot` | `{}` | Snapshot object (below), with `tabId` added by the service worker. |
| `status` | `{}` | `{"connected": true, "host", "version", "hasActiveTab", "activePage", "activeTab"?: {"tabId", "url"?, "title"?}, "documentId"?, "snapshotId"?}`. Tries the content script's `status` method without injecting. |
| `wait` | `{"timeout_ms"?: n, "expect_text"?: string, "gone_text"?: string, "expect_url_contains"?: string, "stable_ms"?: n, "expected"?: {"tabId", "documentId", "snapshotId"}}` | `{"status": "satisfied"\|"timed_out"\|"page_changed"\|"cancelled", "waited_ms": n, "tabId"?: n, "documentId"?: string, "snapshotId"?: n, "url"?: string, "title"?: string}` |
| `click` | `{"expected": {"tabId": n, "documentId": string, "snapshotId": n, "ref": n}}` | `{"changed": bool, "snapshotId": n, "documentId": string, "tabId": n, "navigated"?: bool, "url"?: string, "title"?: string}` |
| `focus` | same expected shape as `click` | same observation shape |
| `type` | `{"expected": {"tabId": n, "documentId": string, "snapshotId": n, "ref"?: n}, "text": string, "replace"?: bool}` | same observation shape |
| `select` | `{"expected": {"tabId": n, "documentId": string, "snapshotId": n, "ref": n}, "option": string}` | same observation shape |
| `scroll` | `{"expected": {"tabId": n, "documentId": string, "snapshotId": n}, "dx": n, "dy": n}` | same observation shape plus `scrollX` and `scrollY` |

`type` without `expected.ref` targets the focused editable element.
The content script uses the native value setter (so framework-controlled
fields see the change) and dispatches `input` and `change`; for
`contenteditable` it focuses, places the selection and calls
`document.execCommand("insertText", false, text)`. `replace: true` replaces
the current text; otherwise text is inserted at the caret or appended.

Response:

```json
{"id": 3, "ok": true, "result": {"changed": true, "snapshotId": 3, "documentId": "8a1c...", "tabId": 12}}
```

```json
{"id": 3, "ok": false, "error": {"code": "stale_ref", "message": "These references are from an older snapshot. Take a fresh browser snapshot."}}
```

`DOMResponse.response(from:)` never throws: malformed lines become
`id: 0`, `ok: false`, code `malformed_response`.

Snapshot object produced by `content.js` (with `tabId` added by
`background.js`) and decoded by `DOMSnapshot`:

```json
{
  "snapshotId": 2,
  "tabId": 12,
  "documentId": "8a1c...",
  "url": "https://example.com/search",
  "title": "Example Search",
  "viewport": {"width": 1280, "height": 800, "scrollX": 0, "scrollY": 120, "dpr": 2},
  "selection": "cats",
  "elements": [
    {"ref": 1, "role": "button", "name": "Send", "rect": {"x": 10, "y": 20, "w": 80, "h": 24}, "visible": true, "enabled": true, "tag": "button", "type": "submit", "secure": false},
    {"ref": 2, "role": "text field", "name": "Search", "value": "cats", "rect": {"x": 200, "y": 40, "w": 300, "h": 28}, "visible": true, "enabled": true, "tag": "input", "type": "search", "secure": false},
    {"ref": 3, "role": "password field", "name": "Password", "rect": {"x": 200, "y": 80, "w": 300, "h": 28}, "visible": true, "enabled": true, "tag": "input", "type": "password", "secure": true, "protected": true},
    {"ref": 4, "role": "text field", "name": "One-time code", "rect": {"x": 200, "y": 120, "w": 300, "h": 28}, "visible": true, "enabled": true, "tag": "input", "type": "text", "secure": false, "protected": true}
  ],
  "text": "Sign in ..."
}
```

Element refs are assigned `1..N` in document order for each snapshot. A new
snapshot replaces the content script's ref map; actions also clear it. Old
refs fail with `unknown_ref` or `stale_ref` depending on whether the snapshot
version or the map entry is missing. `DOMElement` accepts `enabled` or
`disabled` (and flat `x`/`y`/`w`/`h` fields); `DOMSnapshot` accepts flat
`viewportWidth`/`viewportHeight`/`scrollX`/`scrollY`/`dpr` fields when nested
objects are absent.

A password input is marked `secure: true` and `protected: true`.
`autocomplete` values `current-password`, `new-password` and `one-time-code`
are also marked `protected: true`. Protected values are never read into the
snapshot and actions on them are refused with `protected_field`.

Error codes from the extension: `bad_params`, `unknown_ref`, `stale_ref`,
`page_changed`, `element_disabled`, `element_hidden`, `element_not_visible`,
`element_not_focusable`, `protected_field`, `secure_field`,
`unsupported_element`, `option_not_found`, `no_focus`, `unsupported_method`,
`internal_error`. From the service worker: `no_active_tab`, `unsupported_page`,
`content_unavailable`, `bad_request`, `bridge_error`. The host relay adds
`bad_request` for invalid app requests and `bridge_timeout` when the extension
does not answer in time. The transport maps a missing host to
`transportUnavailable`. The app adds `malformed_response` for unreadable
replies.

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
- A `secure` or `protected` element never prints its value, even if a value
  is present.
- `hidden` and `disabled` are appended to element lines when true.

## Connection diagnostics

Settings › Connections shows the four conditions separately so a failure
points at the right step:

| Row | Meaning |
|---|---|
| Host manifest | `BrowserBridgeInstaller.installedManifests()` found a manifest (`installedCount > 0`). |
| Host process | A status probe reached the relay socket (`hostRunning`). |
| Extension | The service worker answered `status` (`connected`). |
| Active page | The top-frame content script answered `status` for the active tab (`activePage`). |

`BrowserBridgeService.status(hostRegistered:timeoutMilliseconds:)` sends one
`status` command with a short deadline (default 1500 ms) and returns
`BrowserConnectionStatus` with `hostRegistered`, `hostRunning`, `connected`,
`activePage`, `version` and a structural `error` code (`transport_unavailable`,
`bridge_timeout`, `invalid_response`, ...). The Refresh button probes again.
The `browser_status` tool exposes the same four states (`hostRegistered`,
`hostRunning`, `connected`, `activePage`, `version`, `error`) so the model can
report a limitation instead of assuming a page action failed.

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
named `NativeMessagingHosts`, and writes the manifest into every one it finds.
It:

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
- **Refs are scoped to one snapshot and one document.** Actions carry
  `tabId`, `documentId` and `snapshotId`. A tab switch, reload, navigation,
  reused ref or changed element label fails with `page_changed` or
  `stale_ref` before any event is dispatched. Actions bump the snapshot
  version and clear the ref map.
- **Passwords and protected fields are never read or acted on.** Password
  inputs and one-time-code `autocomplete` fields omit their value and are
  marked `secure`/`protected`; the formatter hides protected values; actions
  refuse protected fields, disabled elements and hidden elements with
  `protected_field`, `element_disabled` and `element_hidden`. `type` also
  fails on a focused protected field without an explicit ref.
- **No eval, no network, no persistence.** The extension has no network code,
  stores nothing, and logs nothing.
- **Bounded inputs and outputs.** Snapshots cap at 300 elements and 8000
  characters of text; socket messages cap at 4 MB; native messages cap at
  8 MB; the formatter caps elements and text again. Host command replies time
  out after 15 seconds; `browser_wait` is capped at 10 seconds.
- **Untrusted replies are validated.** Malformed or oversized frames are
  rejected, replies must match the request id, and errors are normalized
  before reaching the model. Tool messages map structural codes to fixed safe
  text and never forward extension messages verbatim.
- **Tool policy in the engine gate.** The engine records element names from
  the latest `browser_snapshot` and applies the same asking-first rules as
  native controls: `browser_click` or `browser_select` on Send, Delete,
  Remove, Buy, Purchase, Pay, Confirm, Allow, Continue or Submit asks first;
  `browser_type` into a field named Password, Passcode, Secret, Token or Key
  (or a secure/protected element) asks first; target actions without a fresh
  `browser_snapshot` are denied. A successful browser action clears the
  engine's browser element map.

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
  `browser_wait` is limited to 10 s per call; call it again or check
  `browser_status` for longer waits.
- Only the active tab's top-level document is read. Additional frames,
  cross-origin iframes, shadow DOM internals, PDF viewers and browser-internal
  pages are not available. No all-frame injection is performed.
- `file://` pages only work if the user turns on file URL access for the
  extension.
- There is no key press command and no screenshot; pixel and keyboard work
  stays with the screen tools.
- Every browser action requires a fresh `browser_snapshot`; this is
  intentional and prevents stale refs. Clicking a control that triggers a
  navigation may report `page_changed` instead of an observation because the
  content script is unloaded before it can reply; take a fresh snapshot.
- Elements inside closed shadow roots or behind `content-visibility` caches
  may appear hidden or be missing.

## Integration notes

`ReadOnlyBrowserSnapshot` accepts a bounded frame from an authorized,
caller-owned stream. It accepts only a web origin and control geometry, with
no action handles. The production app uses the socket transport and relay
described above; the legacy read-only host handler remains for tests and
manual checks and accepts snapshot requests only.

What is wired today:

- **Engine catalog and gate** (`docs/protocol.md`): `browser_snapshot`,
  `browser_click`, `browser_focus`, `browser_type`, `browser_select`,
  `browser_scroll`, `browser_wait`, `browser_status`, `browser_tabs` and
  `browser_tab_select` are defined in `engine/src/catalog.zig`.
  `engine/src/gate.zig` keeps a browser element map from the latest
  `browser_snapshot` result (updated and cleared by `engine/src/session.zig`
  on snapshot/action outcomes) and applies the browser ask/deny rules.
- **Tool layer** (`apps/macos/Sources/MacKit/Tools/ExtraTools.swift`):
  `BrowserBridgeService` attaches the current tab, document and snapshot
  identity to every action; snapshots and action observations update it.
  `browser_wait` binds to the current document and returns a structured
  status; `browser_status` returns the four connection states.
  `browser_tab_select` invalidates the old identity and refreshes a snapshot
  after selecting the tab. Refs are validated as positive integers before
  reaching the bridge.
- **App entry** (`apps/macos/Sources/MacApp/MacMain.swift`): host mode runs
  `BrowserHostRelay` with no UI; normal launch configures
  `BrowserBridgeService.shared` with `BrowserSocketTransport` before starting
  `NSApplication`.
- **Settings** (`ConnectionsSettingsPane`): validates the extension ID,
  installs, removes and reports manifests through `BrowserBridgeInstaller`
  using the app's main executable path, and shows host manifest, host process,
  extension and active page states separately with Refresh.
- **Checks** (`apps/macos/Sources/MacAppTest/BrowserBridgeChecks.swift`):
  exercise framing, socket permissions, stale-socket replacement, timeout,
  relay command/response mapping, EOF cleanup, command identity parsing,
  action observation and stale-ref validation, wait results, status probe
  parsing and timeout, in temp directories with fake stdio and no browsers.
