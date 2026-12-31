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

Cancels the active turn (barge-in / Esc). Emits `turn.done: cancelled` if a turn was active and returns to `listening` when a session is open, otherwise `idle`.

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

A safe, structural error or status. `open` is optional (`brains`, `permissions`, `settings`). Codes: `missing_key`, `bad_config`, `provider_error`, `timeout`, `unreachable`, `max_steps`, `cancelled`.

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
| `wait` | `{"ms"?: n, "timeout_ms"?: n, "poll_ms"?: n, "expect_text"?: string, "gone_text"?: string, "expect_role"?: string, "expect_title"?: string, "expect_focus"?: string, "field"?: "#N", "value"?: string, "expect_window"?: string, "expect_app"?: string, "stable_ms"?: n, "region"?: {"x": n, "y": n, "w": n, "h": n}}` | `{"status": "satisfied"\|"timed_out"\|"target_changed"\|"cancelled"\|"unavailable", "waited_ms": n, "matched"?: bool}` |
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
| `mcp_call` | `{"server": string, "tool": string, "arguments"?: object}` | `{"ok": bool, "text": string}` |
| `ui_toggle` | `{"target": "#3", "on"?: bool}` | `{"changed": bool, "state": bool}` |
| `ui_select` | `{"target": "#3", "option": string}` | `{"changed": bool, "selected": bool, "option": string}` |
| `ui_expand` | `{"target": "#3"}` | `{"changed": bool, "expanded": bool}` |
| `ui_collapse` | `{"target": "#3"}` | `{"changed": bool, "expanded": bool}` |
| `app_list` | `{}` | `{"apps": [{"name": string, "path": string, "running": bool, "bundle_id"?: string}]}` |
| `app_close` | `{"name": string}` | `{"closed": bool, "app"?: string, "needs_user_input"?: bool}` |
| `window_close` | `{"app"?: string, "title"?: string}` | `{"closed": bool, "app"?: string, "title"?: string}` |
| `window_restore` | `{"app"?: string, "title"?: string}` | `{"restored": bool, "minimized": bool, "frontmost": bool}` |
| `file_scope_set` | `{"path"?: string}` | `{"selected": bool, "path"?: string, "scopes": [string]}` |
| `file_list` | `{"path": string, "limit"?: n}` | `{"path": string, "entries": [{"name": string, "size": n, "is_dir": bool}], "truncated": bool}` |
| `file_read` | `{"path": string, "offset"?: n, "limit"?: n}` | `{"path": string, "text": string, "offset": n, "bytes_read": n, "total_size": n, "truncated": bool}` |
| `file_open` | `{"path": string}` | `{"opened": bool}` |
| `file_copy` | `{"sources": [string], "destination": string, "mode": "copy"\|"move", "replace"?: bool}` | `{"mode": string, "count": n, "verified": true}` |
| `file_clipboard_set` | `{"paths": [string]}` | `{"set": bool, "count": n}` |
| `ui_drag` | `{"from_x"?: n, "from_y"?: n, "to_x"?: n, "to_y"?: n, "from_target"?: "#3", "to_target"?: "#4", "duration_ms"?: n}` | `{"dragged": bool, "from_x": n, "from_y": n, "to_x": n, "to_y": n}` |
| `ui_hold` | `{"keys"?: string, "x"?: n, "y"?: n, "duration_ms"?: n}` | `{"held_ms": n, "released": bool}` |
| `ui_move_relative` | `{"dx": n, "dy": n}` | `{"moved": true, "x": n, "y": n}` |
| `draw_stroke` | `{"points": [{"x": n, "y": n}], "duration_ms"?: n}` | `{"stroked": true, "points": n, "duration_ms": n}` |
| `ui_select_region` | `{"timeout_ms"?: n}` | `{"selected": bool, "x"?: n, "y"?: n, "w"?: n, "h"?: n, "status"?: "cancelled"\|"timed_out"\|"unavailable"}` |
| `overlay_numbers` | `{"targets"?: ["#3"], "elements"?: [{"x": n, "y": n, "w": n, "h": n, "label"?: string}]}` | `{"numbered": n}` |
| `clear_marks` | `{}` | `{"cleared": true}` |

`wait` is state-based: it reads once, rechecks after a short debounce, then polls on a bounded interval against one monotonic deadline. Without a condition `ms` is a fixed delay (`{"waited_ms": n}`). With a condition, `ms` is an optional initial delay before the first check and `timeout_ms` bounds the condition wait (default 3000 ms, clamped to 0..15000). Condition names, in priority order: `expect_text` (text present), `gone_text` (text gone), `expect_role`/`expect_title`/`expect_focus` (focused element), `field` with optional `value` (field state; without `value` the wait ends when the field is readable), `expect_window`/`expect_app` (a window matches), `stable_ms` with optional `region` (the region stays unchanged for that long). `poll_ms` is clamped to 50..2000. The result always carries `status` and `waited_ms`; condition waits also carry `matched`. `timed_out` is never reported as a match. `target_changed` means the foreground app, window, display or scale changed; `unavailable` means the observation could not be read (permission, Secure Input, excluded app or target gone); `cancelled` means the turn or call was cancelled.

Tool results from mutating tools may carry a top-level `effect` object beside `ok`, `output` and `error`: `{"status": "verified"\|"contradicted"\|"unknown", "evidence": "ax_value"\|"selection"\|"window"\|"visual"\|"none"}`. It records what the app observed locally and never contains screen text or typed content. `ui_type` and `ui_set_value` verify the intended editor and preserve user edits (`unexpected_edit`); `target_changed` means the target moved or changed before or during the action.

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

`skills_list` returns at most 20 saved skills, each with at most 40 steps. `mcp_call` reads `~/Library/Application Support/Mac/mcp.json`, fails with `mcp_server_not_configured` when the named server is absent, and maps MCP failures to `mcp_failed` with a safe message (no server content). Its text is capped at 16,000 characters.

## Safety gate

The engine checks every `tool.call` before it is emitted. Rules live in `engine/src/gate.zig`:

- **deny** (hard, no confirmation): catastrophic shell commands (`rm -rf /`, `rm -rf ~`, `sudo rm`, `mkfs`, `dd … of=/dev/…`, `diskutil eraseDisk`, fork bombs).
- **deny** `ui_click` and `ui_press` unless the target resolves to a labeled control in the latest screen read.
- **ask** (send `confirm`, wait for `permission.decision`):
  - every `shell_run` call;
  - every `mcp_call` call (runs a user-configured external tool; the reason names the tool and server);
  - `ui_click` / `ui_press` whose target element's title matches send, delete, remove, buy, purchase, pay, confirm, allow, continue or submit (whole words, case-insensitive);
  - `ui_set_value` or `ui_type` into an element whose title matches password, passcode, secret, token or key.
- **allow**: everything else, including screen memory recall, screen zoom, context digest, browser bridge tools and skills listing.

`confirm` denial adds a `tool.result` error with `error: "declined_by_user"` and the turn continues.

## Engine behaviour summary

- A turn starts on `user.final`. The engine builds `system + history + user` for the provider, streams the reply, runs any tool calls one at a time (waiting for each `tool.result`), appends results and repeats until the model replies with text and no tool calls, or a limit is hit.
- Limits: 12 model calls and 24 tool calls per turn. An identical `name + arguments` call may not run twice in a row; a second repeat is blocked with `error: "repeated_call"`.
- On success: `say`, then `turn.done: ok`, then `state: listening` (if session open).
- On provider/config failure: `notice` with a code, `turn.done: failed`, then `state: listening`.
- On cancellation: `turn.done: cancelled`; stale provider output and late `tool.result` messages are ignored.
- `screen_shot` tool results are converted to an image attachment for the next provider request; the raw `image_base64` is never put in text context.
