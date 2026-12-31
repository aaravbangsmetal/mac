# Protocol

The app and the engine talk only through `include/mac_core.h`. Every message is one UTF-8 JSON object. The app sends messages with `mac_core_send`; the engine emits messages that the app reads with `mac_core_poll` / `mac_core_wait`. Each returned event is NUL-terminated and may contain a trailing newline.

Unknown message types are ignored. Unknown fields are ignored. All IDs are opaque strings chosen by the sender.

## App → engine

### `configure`

```json
{"type":"configure","provider":"openai","base_url":"https://api.openai.com/v1","model":"gpt-4.1-mini","api_key":"sk-...","language":"en","speak":false}
```

All fields except `type` are optional. Omitted fields keep their current value; an empty string clears a field. `provider` is one of `openai` (any OpenAI-compatible chat-completions endpoint), `anthropic`, or `mock` (deterministic local provider for tests; no network). `base_url` must be `https://` except for loopback (`http://127.0.0.1`, `http://localhost`). The engine acknowledges with `configured`.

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

Coordinates are global macOS screen points. For `screen_shot`, image pixels are points × `scale`.

## Safety gate

The engine checks every `tool.call` before it is emitted. Rules live in `engine/src/gate.zig`:

- **deny** (hard, no confirmation): catastrophic shell commands (`rm -rf /`, `rm -rf ~`, `sudo rm`, `mkfs`, `dd … of=/dev/…`, `diskutil eraseDisk`, fork bombs).
- **deny** `ui_click` and `ui_press` unless the target resolves to a labeled control in the latest screen read.
- **ask** (send `confirm`, wait for `permission.decision`):
  - every `shell_run` call;
  - `ui_click` / `ui_press` whose target element's title matches send, delete, remove, buy, purchase, pay, confirm, allow, continue or submit (whole words, case-insensitive);
  - `ui_set_value` or `ui_type` into an element whose title matches password, passcode, secret, token or key.
- **allow**: everything else.

`confirm` denial adds a `tool.result` error with `error: "declined_by_user"` and the turn continues.

## Engine behaviour summary

- A turn starts on `user.final`. The engine builds `system + history + user` for the provider, streams the reply, runs any tool calls one at a time (waiting for each `tool.result`), appends results and repeats until the model replies with text and no tool calls, or a limit is hit.
- Limits: 12 model calls and 24 tool calls per turn. An identical `name + arguments` call may not run twice in a row; a second repeat is blocked with `error: "repeated_call"`.
- On success: `say`, then `turn.done: ok`, then `state: listening` (if session open).
- On provider/config failure: `notice` with a code, `turn.done: failed`, then `state: listening`.
- On cancellation: `turn.done: cancelled`; stale provider output and late `tool.result` messages are ignored.
- `screen_shot` tool results are converted to an image attachment for the next provider request; the raw `image_base64` is never put in text context.
