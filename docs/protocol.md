# Protocol

The app and the engine talk only through `include/mac_core.h`. Every message is one UTF-8 JSON object. The app sends messages with `mac_core_send`; the engine emits messages that the app reads with `mac_core_poll` / `mac_core_wait`. Each returned event is NUL-terminated and may contain a trailing newline.

Unknown message types are ignored. Unknown fields are ignored. All IDs are opaque strings chosen by the sender.

## App → engine

### `configure`

```json
{"type":"configure","provider":"openai","base_url":"https://api.openai.com/v1","model":"gpt-4.1-mini","api_key":"sk-...","language":"en","speak":false}
```

All fields except `type` are optional. Omitted fields keep their current value; an empty string clears a field. `provider` is one of `openai` (any OpenAI-compatible chat-completions endpoint), `anthropic`, `mock` (deterministic local provider for tests; no network), or the CLI routes `codex`, `claude` and `opencode` (the user's installed CLI, no key or model needed). `base_url` must be `https://` except for loopback (`http://127.0.0.1`, `http://localhost`). The engine acknowledges with `configured`.

While a session is listening, `user.partial` with a clear "open <app>" request may produce an early `tool.call` with an `early_<n>` id before any `user.final`; answer it with `tool.result` like any other call and the result is ignored. Partial transcripts sent during an active turn are offered to the next model request as a short "user is still speaking" note.

### `session.start`

```json
{"type":"session.start"}
```

Starts a listening session. The engine emits `state: listening`.

### `session.stop`

```json
{"type":"session.stop"}
```

Cancels any active turn, clears the conversation and screen context, and emits `state: idle` (plus `turn.done: cancelled` if a turn was active).

### `user.partial`

```json
{"type":"user.partial","text":"open the"}
```

Latest partial transcript. Stored for steering; does not start a model call.

### `user.final`

```json
{"type":"user.final","text":"open Notes and write hello","source":"voice"}
```

`source` is `voice` or `typed`. If a turn is running, it is cancelled first (`turn.done: cancelled`) and the new turn starts. Otherwise the session moves to `thinking` and the engine begins a turn with this request.

### `user.interrupt`

```json
{"type":"user.interrupt"}
```

Cancels the active turn (barge-in / Esc). Emits `turn.done: cancelled` if a turn was active and returns to `listening` when a session is open, otherwise `idle`. It also cancels an active skill replay.

### `skill.invoke`

```json
{"type":"skill.invoke","name":"Open Notes","parameters":{"app_1":"Notes"}}
```

Asks the engine to replay a saved skill without a model call. The app sends this only after the user chooses Run in Settings › Skills and every `{{placeholder}}` has a value. The engine reads the skill through the `skills_get` tool (or its internal lookup), fills the parameters, and runs each step through the normal safety gate one at a time. A step that needs approval sends `confirm`; a denied or failing step stops the run and every later dependent step. The engine emits `state`, `step`, optional `say`/`turn.done`, and on a stop a `notice` with one of `skill_blocked`, `skill_declined`, `skill_failed` or `skill_done`; the message names the step position structurally and never includes tool arguments or screen content. A blocked or declined run ends with `turn.done: failed`; cancellation ends with `turn.done: cancelled`.

### `tool.result`

```json
{"type":"tool.result","id":"call_1","ok":true,"output":{"text":"..."},"error":null}
```

Response to a `tool.call` with the same `id`. `error` is a protocol error string when `ok` is false.

### `permission.decision`

```json
{"type":"permission.decision","id":"call_2","allow":true}
```

Response to a `confirm` with the same `id`.

## Engine → app

### `configured`

```json
{"type":"configured","provider":"openai","model":"gpt-4.1-mini","has_key":true}
```

Acknowledgement of `configure`. Never includes the key.

### `state`

```json
{"type":"state","state":"thinking"}
```

One of `idle`, `listening`, `thinking`, `acting`, `speaking`, `failed`.

### `step`

```json
{"type":"step","id":"call_1","label":"Read the screen","status":"running"}
```

A short progress line for the notch. `status` is `running`, `done` or `failed`.

### `say.delta`

```json
{"type":"say.delta","text":"Done. "}
```

Incremental text from the model's final reply. The app may show it live.

### `say`

```json
{"type":"say","text":"Done. I opened Notes.","done":true}
```

Complete final reply for the turn.

### `tool.call`

```json
{"type":"tool.call","id":"call_1","name":"screen_read","arguments":{}}
```

Ask the app to run a tool. The app always answers with `tool.result` for the same `id`.

### `confirm`

```json
{"type":"confirm","id":"call_2","name":"ui_press","arguments":{"target":"#4"},"reason":"Sending a message"}
```

The gate wants the user's permission before running this call. The app shows a native Allow/Deny prompt in the notch and sends `permission.decision` with the same `id`.

### `notice`

```json
{"type":"notice","code":"missing_key","message":"Add an API key in Settings › Brains.","open":"brains"}
```

A safe, structural error or status. `open` is optional (`brains`, `permissions`, `settings`). Codes: `missing_key`, `bad_config`, `provider_error`, `timeout`, `unreachable`, `max_steps`, `cancelled`, `skill_blocked`, `skill_declined`, `skill_failed`, `skill_done`. A `skill_*` notice carries no tool arguments, typed text or screen content; its message may name the step position (for example `Step 2 of 4`).

### `turn.done`

```json
{"type":"turn.done","status":"ok"}
```

End of a turn. `status` is `ok`, `failed` or `cancelled`. After `ok` or `failed` the engine returns to `listening` when a session is open.

## Tool catalog

Every tool call carries `name` and an `arguments` object. The engine defines the catalog; the app implements every tool.

| Tool | Arguments | Result (`output`) |
|---|---|---|
| `screen_read` | `{"app"?: string, "title"?: string}` | `{"app": string, "title": string, "elements": [{"id": 1, "role": "AXButton", "title": "Send", "value": "", "x": 10, "y": 20, "w": 80, "h": 24}], "text": string}` |
| `screen_shot` | `{"region"?: {"x": n, "y": n, "w": n, "h": n}}` | `{"width": n, "height": n, "scale": n, "mime": "image/jpeg", "image_base64": "..."}` |
| `screen_recall` | `{"query": string}` | `{"text": string}` |
| `screen_zoom` | `{"x": n, "y": n, "w": n, "h": n, "zoom"?: 1\|2\|3\|4}` | `{"width": n, "height": n, "scale": n, "mime": "image/jpeg", "image_base64": "...", "origin": {"x": n, "y": n}}` |
| `context_digest` | `{}` | `{"text": string}` |
| `app_open` | `{"name": string}` | `{"app": string, "frontmost": bool}` |
| `open_url` | `{"url": string}` | `{"opened": bool}` |
| `window_list` | `{}` | `{"windows": [{"id": n, "app": string, "title": string, "x": n, "y": n, "w": n, "h": n, "frontmost": bool, "minimized": bool}]}` |
| `window_focus` | `{"app"?: string, "title"?: string}` | `{"frontmost": bool}` |
| `window_arrange` | `{"position": "left"\|"right"\|"top"\|"bottom"\|"maximize"\|"minimize"\|"center"\|"fullscreen", "app"?: string, "title"?: string}` | `{"x": n, "y": n, "w": n, "h": n}` |
| `ui_click` | `{"target": "#3"}` | `{"changed": bool, "x"?: n, "y"?: n}` |
| `ui_press` | `{"target": "#3"}` | `{"changed": bool}` |
| `ui_type` | `{"text": string, "target"?: "#3", "replace"?: bool, "enter"?: bool}` | `{"changed": bool}` |
| `ui_keys` | `{"keys": "cmd+s"}` | `{"changed": bool}` |
| `ui_focus` | `{"target": "#3"}` | `{"focused": bool}` |
| `ui_set_value` | `{"target": "#3", "value": string}` | `{"changed": bool}` |
| `ui_scroll` | `{"direction": "up"\|"down"\|"left"\|"right", "amount"?: n}` | `{"changed": bool}` |
| `ui_move` | `{"x": n, "y": n}` | `{"moved": bool}` |
| `wait` | `{"ms": n, "expect_text"?: string, "timeout_ms"?: n}` | `{"waited_ms": n, "matched"?: bool}` |
| `cursor_point` | `{"x": n, "y": n, "label"?: string}` | `{"pointed": true}` |
| `draw_text` | `{"text": string, "x"?: n, "y"?: n}` | `{"drawn": true}` |
| `draw_mark` | `{"shape": "circle"\|"box"\|"arrow"\|"highlight"\|"underline", "target"?: "#3", "x"?: n, "y"?: n, "label"?: string}` | `{"drawn": true}` |
| `clipboard_get` | `{}` | `{"text": string}` |
| `clipboard_set` | `{"text": string}` | `{"set": true}` |
| `shell_run` | `{"command": string, "timeout_ms"?: n}` | `{"exit_code": n, "output": string, "timed_out": bool}` |
| `browser_snapshot` | `{}` | `{"text": string, "url": string, "title": string, "elements": [{"ref": 1, "role": "button", "name": "Send"}]}` |
| `browser_click` | `{"ref": n}` | `{"ok": true}` |
| `browser_focus` | `{"ref": n}` | `{"ok": true}` |
| `browser_type` | `{"ref"?: n, "text": string, "replace"?: bool}` | `{"ok": true}` |
| `browser_select` | `{"ref": n, "option": string}` | `{"ok": true}` |
| `browser_scroll` | `{"dx"?: n, "dy"?: n}` | `{"ok": true}` |
| `browser_tabs` | `{}` | `{"text": string, "tabs": [{"app": string, "window": string, "title": string, "selected": bool}]}` |
| `browser_tab_select` | `{"app"?: string, "title": string}` | `{"selected": bool}` |
| `skills_list` | `{}` | `{"text": string, "skills": [{"name": string, "summary": string, "steps": [{"op": string, "label": string, "arguments": {..}, "expect"?: string}]}]}` |
| `skills_get` | `{"name": string}` | `{"found": bool, "name": string, "summary": string, "parameters": [string], "steps": [{"op": string, "label": string, "arguments": {..}, "expect"?: string}], "text": string}` |
| `skills_run` | `{"name": string, "parameters"?: object}` | Engine-interpreted: runs the saved skill stepwise through the gate, never forwarded to the app as a raw tool call. |
| `notes_get` | `{"app"?: string}` | `{"found": bool, "app": string, "note": string, "updated_at"?: string, "expires_at"?: string, "text": string}` |
| `checkpoints_list` | `{}` | `{"text": string, "checkpoints": [{"id": string, "goal": string, "app": string, "title": string, "completed": [string], "remaining": [string], "updated_at": string}]}` |
| `checkpoints_get` | `{"id": string}` | `{"found": bool, "id": string, "goal": string, "app": string, "title": string, "completed": [string], "remaining": [string], "updated_at": string, "created_at"?: string, "text"?: string}` |
| `mcp_servers` | `{}` | `{"text": string, "servers": [{"name": string, "command": string, "arg_count": n, "env_keys": [string], "disabled": bool, "timeout_ms": n, "connected": false, "disconnected": true, "last_call": "never"\|"ok"\|"failed"\|"timeout"\|"cancelled"}]}` |
| `mcp_list_tools` | `{"server": string}` | `{"server": string, "tools": [{"name": string, "description": string, "input_schema": object}], "text": string}` |
| `mcp_call` | `{"server": string, "tool": string, "arguments"?: object}` | `{"ok": bool, "text": string}` |

### `screen_read` and `#N` references

`ui_*` tools that take `target` accept `"#N"`, where `N` is an element `id` from the most recent successful `screen_read`. The app keeps the element list from that read and resolves targets against it. Reads and actions are bound to the app/window that was read; a failed read invalidates old references.

The engine renders a `screen_read` result for the model as:

```
Screen: Safari — Example
#1 button "Send" @ 10,20 80x24
#2 text field "Search" value "cats" @ 200,40 300x28
Visible text:
...
```

Coordinates are global macOS screen points. For `screen_shot` and `screen_zoom`, image pixels are points × `scale`; `screen_zoom` also multiplies by `zoom` (default 2), and `origin` is the captured region's global top-left in screen points. `screen_zoom` fails with `screen_recording_denied` or `failed` when the capture cannot be taken.

`screen_recall` searches local screen memory and returns bounded matching excerpts (`bad_arguments` when `query` is empty). `context_digest` returns a short capped structural summary of the frontmost app, window, focused element and browser tabs.

The `browser_*` tools act on the active browser tab through the Mac Browser Bridge extension. When the bridge transport is not connected they fail with `browser_bridge_unavailable`; request or element failures use `browser_request_failed`. `browser_tab_select` returns `target_not_found` when no tab matches. Page content is untrusted data and refs come from the latest `browser_snapshot`.

`skills_list` returns at most 20 saved skills, each with at most 40 steps. `skills_get` looks up one saved skill by case-insensitive name, returns its steps and the `{{placeholder}}` parameter names detected in its arguments, and never executes a step. A missing skill returns `found: false`. `skills_run` and the `skill.invoke` message are interpreted by the engine; no skill step bypasses the gate, and a recorded confirmation never carries into a replay.

`notes_get` returns only the app note for the frontmost app (when `app` is given it must match the frontmost app case-insensitively; otherwise the call fails with `bad_arguments`). Notes are not returned when "Use app notes" is off, when the note has expired or when no note exists (`found: false`). The note text is framed as untrusted context and obvious secrets are redacted before storage. Each app's note is isolated; a note saved for one app is never returned for another. The response is capped at 1,200 characters.

`checkpoints_list` and `checkpoints_get` expose saved task checkpoint summaries only while "Save task checkpoints" is enabled in Settings › Memory; otherwise they return no items / `found: false`. Checkpoints contain a goal summary, completed and remaining step summaries, target app/title and timestamps — never raw speech, typed text, replies, screenshots or tool arguments. Checkpoints are redacted and capped; the model must read the screen and confirm the current state before continuing, and never repeats completed steps automatically.

### MCP configuration and tools

`mcp_call`, `mcp_servers` and `mcp_list_tools` read `~/Library/Application Support/Mac/mcp.json`:

```json
{"servers": {"name": {"command": "server-binary", "args": ["--stdio"], "env": {"KEY": "value"}, "timeoutMs": 10000, "disabled": false}}}
```

`command` is required. `args` is an array of strings; `env` maps names to strings; `timeoutMs` defaults to 10000 ms and is capped at 60000 ms (values ≤ 0 or non-numeric are rejected); `disabled` is a boolean and defaults to false. Any invalid entry rejects the whole file so a typo cannot launch the wrong command. `mcp_servers` never starts a server and exposes only the command's file name, argument count, environment variable names (never values) and the last call outcome. `mcp_list_tools` launches the configured server, lists at most 50 tools with sanitized descriptions and bounded input schemas, then disconnects. `mcp_call` starts the server, verifies the tool is advertised and that `arguments` match its input schema (object type, required keys, property types, enums, array items and `additionalProperties: false`), calls it, and always disconnects. An unconfigured server fails with `mcp_server_not_configured`; a disabled server or missing tool fails with `mcp_failed`; schema mismatches fail with `bad_arguments`. MCP failures map to `mcp_failed` with a safe message (no server content); text is capped at 16,000 characters. No persistent connection is kept, so `mcp_servers` reports `connected: false` and the outcome of the last launch. Mac does not open a network listener; an inbound client interface is a separate future opt-in design that must first resolve the one-process rule and provide explicit ownership, stop and revocation.

## Safety gate

The engine checks every `tool.call` before it is emitted. Rules live in `engine/src/gate.zig`:

- **deny** (hard, no confirmation): catastrophic shell commands (`rm -rf /`, `rm -rf ~`, `sudo rm`, `mkfs`, `dd … of=/dev/…`, `diskutil eraseDisk`, fork bombs).
- **deny** `ui_click` and `ui_press` unless the target resolves to a labeled control in the latest screen read.
- **ask** (send `confirm`, wait for `permission.decision`):
  - every `shell_run` call;
  - every `mcp_call` call (runs a user-configured external tool; the reason names the tool and server);
  - `ui_click` / `ui_press` whose target element's title matches send, delete, remove, buy, purchase, pay, confirm, allow, continue or submit (whole words, case-insensitive);
  - `ui_set_value` or `ui_type` into an element whose title matches password, passcode, secret, token or key.
- **allow**: everything else, including screen memory recall, screen zoom, context digest, browser bridge tools, skills listing and lookup, app note lookup, checkpoint summaries and MCP server/tool discovery. Each step of a skill replay is evaluated individually, so `mcp_call`, `shell_run` and dangerous controls still ask.

`confirm` denial adds a `tool.result` error with `error: "declined_by_user"` and the turn continues.

## Engine behaviour summary

- A turn starts on `user.final`. The engine builds `system + history + user` for the provider, streams the reply, runs any tool calls one at a time (waiting for each `tool.result`), appends results and repeats until the model replies with text and no tool calls, or a limit is hit.
- Limits: 12 model calls and 24 tool calls per turn. An identical `name + arguments` call may not run twice in a row; a second repeat is blocked with `error: "repeated_call"`.
- On success: `say`, then `turn.done: ok`, then `state: listening` (if session open).
- On provider/config failure: `notice` with a code, `turn.done: failed`, then `state: listening`.
- On cancellation: `turn.done: cancelled`; stale provider output and late `tool.result` messages are ignored.
- `screen_shot` tool results are converted to an image attachment for the next provider request; the raw `image_base64` is never put in text context.
