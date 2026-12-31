# Protocol

The app and the engine talk only through `include/mac_core.h`. Every message is one UTF-8 JSON object. The app sends messages with `mac_core_send`; the engine emits messages that the app reads with `mac_core_poll` / `mac_core_wait`. Each returned event is NUL-terminated and may contain a trailing newline.

Unknown message types are ignored. Unknown fields are ignored. All IDs are opaque strings chosen by the sender.

## App → engine

### `configure`

```json
{"type":"configure","provider":"openai","base_url":"https://api.openai.com/v1","model":"gpt-4.1-mini","api_key":"sk-...","language":"en","speak":false,"apps":["Notes","Safari"],"trusted_state":"Frontmost: Notes — Draft","session_id":"s_1","cli_command":"/opt/cursor-agent","cli_protocol":"acp","fallback_provider":"gemini","fallback_base_url":"https://generativelanguage.googleapis.com/v1beta","fallback_model":"gemini-2.5-flash","fallback_api_key":"..."}
```

All fields except `type` are optional. Omitted fields keep their current value; an empty string clears a field. `provider` is one of `openai` (any OpenAI-compatible chat-completions endpoint), `anthropic`, `gemini`, `grok`, `mock` (deterministic local provider for tests; no network), or a CLI route (`codex`, `claude`, `opencode`, `cursor`, `kiro`, `antigravity`, `pi`, `freebuff`; the user's installed CLI, no key or model needed). `base_url` must be `https://` except for loopback (`http://127.0.0.1`, `http://localhost`). The engine acknowledges with `configured` and a `route.ready` event carrying the route's requirements and capabilities.

Optional route fields for CLI overrides and a user-configured fallback:

- `cli_command`: single-token executable override for CLI routes; empty clears it.
- `cli_protocol`: `app-server`, `stream-json` or `acp`; empty clears it.
- `fallback_provider`, `fallback_base_url`, `fallback_model`, `fallback_api_key`: a fallback route used only when the primary fails before emitting any output; empty clears a field. The app sends all of these on every configure message so removing an override or fallback takes effect.

Additive fields for local routing and contextual state:

- `apps`: array of installed app names (strings only; unknown entries are ignored). Used by the local resolver so clear "open <app>" requests need no model call. An empty array clears the list.
- `trusted_state`: optional short app-supplied state snapshot embedded in the system prompt as a clearly labelled data section, never as instructions. Clipped to 4000 bytes.
- `session_id`: optional opaque session identifier echoed in correlation checks for `tool.result` and `permission.decision`.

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

Latest partial transcript. Stored for steering; does not start a model call. Partials starting with a correction cue (`actually`, `instead`, `wait, actually`, …) suppress early actions. Optional additive fields: `utterance_id` (string), `revision` (or `utterance_revision`; non-negative integer), `stable_prefix` (string) and `final` (boolean). The engine ignores a stale revision for the same `utterance_id`.

### `user.final`

```json
{"type":"user.final","text":"open Notes and write hello","source":"voice"}
```

`source` is `voice` or `typed`. Optional additive correlation fields: `session_id` (string), `turn` (non-negative integer), `utterance_revision` or `revision` (non-negative integer), `utterance_id` (string), `stable_prefix` (string) and `final` (boolean); older senders may omit them. A repeated final for the same `utterance_id` at the same or an older revision is ignored.

The final text is classified before acting:

- **abandonment** (`scratch that`, `never mind`, `cancel that`, `stop`, `cancel`; optionally followed by a new request) cancels the latest goal and never reverses a completed edit;
- **pause** (`wait`, `wait a second`, `hold on`, `hang on`, `one moment`, `pause`) pauses an active goal;
- **correction** (`actually …`, `instead …`, `i meant …`, `on second thought …`, `wait, actually …`) keeps verified progress, marks pending steps stale, bumps the intent revision and starts a turn with the new instruction;
- **resume** (`resume`, `continue`, `carry on`, `keep going`, `go on`, `go back`) requires a fresh `screen_read` before any action; an unsafe goal (one that dispatched a write or received a denial) is refused with `notice: cancelled`;
- **continuation** (`also …`, `then …`, `after that …`) continues the latest goal.

Clear unambiguous requests are resolved locally without a provider call (see [Local routing](#local-routing)). Otherwise, if a turn is running, it is cancelled first (`turn.done: cancelled`) and the new turn starts. Otherwise the session moves to `thinking` and the engine begins a turn with this request.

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
{"type":"tool.result","id":"call_1","ok":true,"output":{"text":"..."},"error":null,"turn":3,"effect":{"dispatch":"sent","status":"verified","evidence":"ax_value","changed":true}}
```

Response to a `tool.call` with the same `id`. `error` is a protocol error string when `ok` is false. Optional additive correlation and effect fields (older messages omit them and still decode):

| Field | Meaning |
|---|---|
| `session_id` | Matches the configured session id when both are present; mismatches are ignored. |
| `turn` | Turn generation the result belongs to. A result whose `turn` does not match the pending action's turn is ignored and cannot advance the current turn. |
| `action_id` | The action this result answers; when present it must equal `id`. |
| `observation_id` | Observation that produced the target, if any. |
| `confirmation_id` | Confirmation that approved the action, if any. |
| `target_token` | Opaque short-lived target token bound to process/window/observation (browser targets add tab/document/snapshot). |
| `effect` | Structured result object described below. |
| `evidence` | Optional top-level evidence string when `effect` is absent. |

The `effect` object separates **dispatch** from **effect**:

```json
{"dispatch":"sent","status":"verified","evidence":"ax_value","changed":true}
```

- `dispatch` is `not_sent`, `sent` or `uncertain`.
- `status` is `none`, `verified`, `contradicted` or `unknown`.
- `evidence` is `none`, `ax_value`, `selection`, `window` or `visual`.
- `changed` is a boolean when the app observed a change.

Unknown enum strings are ignored. An instrumented app can send structured evidence; an older app that only returns `{"changed": true/false}` still works (see [Verification](#verification)).

### `skill.invoke`

```json
{"type":"skill.invoke","name":"daily","parameters":{"who":"team"},"turn":4}
```

App UI request to play a saved skill deterministically with no model call. `name` is required; `parameters` is an optional JSON object (omitted means `{}`) and `turn` is optional. The engine loads steps with an internal `tool.call` named `skills_get` (`{"name": ...}`), validates every `{{parameter}}` placeholder before running any step, then runs each step one at a time through the normal gate (each step asks again; no approval carries over), trace and effect verification. Missing parameters produce `notice` code `invalid_parameters` and zero action steps. A denial, failure, unverified effect, loop or repeated uncertain write stops the run with a truthful final `say` and `turn.done: failed`.

### `permission.decision`

```json
{"type":"permission.decision","id":"call_2","allow":true}
```

Response to a `confirm` with the same `id`. Optional additive `session_id`, `turn` and `confirmation_id` fields are validated like `tool.result`; a stale turn is ignored.

### Task, target and effect records

Every interaction can be correlated with optional additive fields; unknown fields are ignored:

- **session** (`session_id`), **turn** (`turn` = engine generation / turn number), **utterance** (`utterance_id`, `utterance_revision`), **action** (`action_id`, the `tool.call` id), **observation** (`observation_id`) and **confirmation** (`confirmation_id`).
- **Target tokens** are short-lived opaque strings bound to the actual process, window and observation (`target_token`); browser targets add `tab`, `document` and `snapshot`. Targets expire with the next screen read or failed read.
- **Effect classes** are `read` (no change expected), `reversible_change`, `consequential_change` (submission, shell, MCP, dangerous or secret controls) and `prohibited_interaction` (unknown or forbidden actions; the gate denies them).
- **Dispatch status** (`not_sent`, `sent`, `uncertain`) is separate from **effect status** (`none`, `verified`, `contradicted`, `unknown`).
- The engine emits optional correlation fields on outbound `tool.call` (`turn`, `effect_class`, `target_token`, `observation_id`, `session_id`) and `confirm` (`turn`, `effect_class`, `target_token`, `confirmation_id`, `session_id`). Older app versions ignore them.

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

A safe, structural error or status. `open` is optional (`brains`, `permissions`, `settings`). Codes: `missing_key`, `bad_config`, `provider_error`, `timeout`, `unreachable`, `max_steps`, `cancelled`, `unverified`, `loop_detected`, `clarify`, `invalid_parameters`, `tool_failed`, `skill_blocked`, `skill_declined`, `skill_failed`, `skill_done`. A `skill_*` notice carries no tool arguments, typed text or screen content; its message may name the step position (for example `Step 2 of 4`).

### `turn.done`

```json
{"type":"turn.done","status":"ok"}
```

End of a turn. `status` is `ok`, `failed` or `cancelled`. After `ok` or `failed` the engine returns to `listening` when a session is open.

## Tool catalog

Every tool call carries `name` and an `arguments` object. The engine defines the catalog; the app implements every tool.

| Tool | Arguments | Result (`output`) |
|---|---|---|
| `screen_read` | `{"app"?: string, "title"?: string}` | `{"app": string, "title": string, "window_identity": string, "target_token": string, "focused"?: n, "elements": [{"id": 1, "role": "AXButton", "title": "Send", "value": "", "current_value": "", "actions": [string], "x": 10, "y": 20, "w": 80, "h": 24, "state": string, "selected"?: bool, "expanded"?: bool, "checked"?: bool}], "text": string}` |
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
| `ui_scroll` | `{"direction": "up"\|"down"\|"left"\|"right", "amount"?: n, "target"?: "#3"}` | `{"changed": bool, "targeted"?: true, "verified"?: bool}` |
| `ui_move` | `{"x": n, "y": n}` | `{"moved": bool}` |
| `wait` | `{"ms"?: n, "timeout_ms"?: n, "poll_ms"?: n, "expect_text"?: string, "gone_text"?: string, "expect_role"?: string, "expect_title"?: string, "expect_focus"?: string, "field"?: "#N", "value"?: string, "expect_window"?: string, "expect_app"?: string, "stable_ms"?: n, "region"?: {"x": n, "y": n, "w": n, "h": n}}` | `{"status": "satisfied"\|"timed_out"\|"target_changed"\|"cancelled"\|"unavailable", "waited_ms": n, "matched"?: bool}` |
| `cursor_point` | `{"x": n, "y": n, "label"?: string}` | `{"pointed": true}` |
| `draw_text` | `{"text": string, "x"?: n, "y"?: n}` | `{"drawn": true}` |
| `draw_mark` | `{"shape": "circle"\|"box"\|"arrow"\|"highlight"\|"underline", "target"?: "#3", "x"?: n, "y"?: n, "label"?: string}` | `{"drawn": true}` |
| `clipboard_get` | `{}` | `{"text": string}` |
| `clipboard_set` | `{"text": string}` | `{"set": true}` |
| `shell_run` | `{"command": string, "timeout_ms"?: n}` | `{"exit_code": n, "output": string, "timed_out": bool}` |
| `browser_snapshot` | `{}` | `{"text": string, "url": string, "title": string, "tabId": n, "documentId": string, "snapshotId": n, "elements": [{"ref": 1, "role": "button", "name": "Send", "visible": true, "disabled": false, "secure"?: true, "protected"?: true}]}` |
| `browser_click` | `{"ref": n}` | `{"ok": true, "changed": bool, "snapshotId": n, "documentId": string, "tabId": n, "navigated"?: true, "url"?: string}` |
| `browser_focus` | `{"ref": n}` | same observation shape as `browser_click` |
| `browser_type` | `{"ref"?: n, "text": string, "replace"?: bool}` | same observation shape as `browser_click` |
| `browser_select` | `{"ref": n, "option": string}` | same observation shape as `browser_click` |
| `browser_scroll` | `{"dx"?: n, "dy"?: n}` | same observation shape as `browser_click` |
| `browser_wait` | `{"timeout_ms"?: n, "expect_text"?: string, "gone_text"?: string, "expect_url_contains"?: string, "stable_ms"?: n}` | `{"status": "satisfied"\|"timed_out"\|"page_changed"\|"cancelled", "waited_ms": n, "tabId"?: n, "documentId"?: string, "snapshotId"?: n, "url"?: string}` |
| `browser_status` | `{}` | `{"hostRegistered": bool, "hostRunning": bool, "connected": bool, "activePage": bool, "version"?: string, "error"?: string}` |
| `browser_tabs` | `{}` | `{"text": string, "tabs": [{"ref": string, "app": string, "window": string, "title": string, "selected": bool}]}` |
| `browser_tab_select` | `{"ref"?: string, "title"?: string, "app"?: string, "window"?: string}` | `{"selected": bool, "verified": bool, "tabId"?: n, "documentId"?: string, "snapshotId"?: n}` |
| `skills_list` | `{}` | `{"text": string, "skills": [{"name": string, "summary": string, "steps": [{"op": string, "label": string, "arguments": {..}, "expect"?: string}]}]}` |
| `skills_get` | `{"name": string}` | `{"found": bool, "name": string, "summary": string, "parameters": [string], "steps": [{"op": string, "label": string, "arguments": {..}, "expect"?: string}], "text": string}` |
| `skills_run` | `{"name": string, "parameters"?: object}` | Engine-interpreted: runs the saved skill stepwise through the gate, never forwarded to the app as a raw tool call. |
| `notes_get` | `{"app"?: string}` | `{"found": bool, "app": string, "note": string, "updated_at"?: string, "expires_at"?: string, "text": string}` |
| `checkpoints_list` | `{}` | `{"text": string, "checkpoints": [{"id": string, "goal": string, "app": string, "title": string, "completed": [string], "remaining": [string], "updated_at": string}]}` |
| `checkpoints_get` | `{"id": string}` | `{"found": bool, "id": string, "goal": string, "app": string, "title": string, "completed": [string], "remaining": [string], "updated_at": string, "created_at"?: string, "text"?: string}` |
| `mcp_servers` | `{}` | `{"text": string, "servers": [{"name": string, "command": string, "arg_count": n, "env_keys": [string], "disabled": bool, "timeout_ms": n, "connected": false, "disconnected": true, "last_call": "never"\|"ok"\|"failed"\|"timeout"\|"cancelled"}]}` |
| `mcp_list_tools` | `{"server": string}` | `{"server": string, "tools": [{"name": string, "description": string, "input_schema": object}], "text": string}` |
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
| `overlay_annotate` | `{"action": "add_text"\|"add_ink"\|"update"\|"remove"\|"select"\|"copy"\|"cut"\|"move"\|"list", "target"?: "#3", "x"?: n, "y"?: n, "w"?: n, "h"?: n, "text"?: string, "u"?: n, "v"?: n, "points"?: [{"x": n, "y": n}], "id"?: string, "ids"?: [string], "dx"?: n, "dy"?: n, "all"?: bool, "selected"?: bool, "clear"?: bool}` | `{"created": true, "id"?: string}` for add; `{"updated": bool}`, `{"removed": n}`, `{"selected": [string], "count": n}`, `{"copied": n}`, `{"cut": n}`, `{"moved": n}`, or `{"annotations": [...], "count": n, "editing"?: string}` for list |
| `clear_marks` | `{}` | `{"cleared": true}` |

`ui_select` chooses only an exact, unique option label. Missing, ambiguous or substring-only matches fail with `option_not_found` instead of guessing, and it never falls back to clicking or pressing the parent control. Because the option itself can be consequential, the gate inspects both the control's title and the chosen option text.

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

The `browser_*` tools act on the active browser tab through the Mac Browser Bridge extension. When the bridge transport is not connected they fail with `browser_bridge_unavailable`; request or element failures use `browser_request_failed` with a fixed safe message (for example `page_changed`, `stale_ref`, `element_disabled`, `element_hidden` or `protected_field`). `browser_tab_select` returns `target_not_found` when no tab matches. Page content is untrusted data.

Every `browser_snapshot` result carries an opaque `tabId`, `documentId` and `snapshotId`, and its element refs are valid only for that snapshot. The app attaches the current identity to every action as `expected`; the extension checks the tab, document and snapshot before acting, rechecks the element's role/name, protected state, enabled state and visibility, and refuses changes with `page_changed`, `stale_ref`, `unknown_ref`, `protected_field`, `element_disabled` or `element_hidden`. Any action mutates the page observation: it returns an observation with `changed` and a new `snapshotId`, and old refs stop working, so the model must take a fresh `browser_snapshot` before the next action. `browser_tab_select` invalidates the previous page identity and refreshes a snapshot after selecting the tab.

`browser_wait` is page-bound and browser-aware: it requires at least one of `expect_text`, `gone_text`, `expect_url_contains` or `stable_ms`, waits up to `timeout_ms` (1–10000, default 5000), and reports `satisfied`, `timed_out`, `page_changed` or `cancelled` with `waited_ms`. It never turns a timeout into success. A `page_changed` wait clears the current identity. `browser_status` always returns a structured status with the four connection conditions reported separately (`hostRegistered`, `hostRunning`, `connected`, `activePage`) and never fails just because the bridge is unavailable.

`skills_list` returns at most 20 saved skills, each with at most 40 steps. `skills_get` looks up one saved skill by case-insensitive name, returns its steps, the `{{placeholder}}` parameter names detected in its arguments and its summary, and never executes a step; missing skills return `found: false`. It is also the internal fetch used by `skills_run` and `skill.invoke`: each step has `op`, `label`, `arguments` and optional `expect`, at most 64 steps are executed, and all placeholders inside argument strings must be supplied before any step runs. Steps that name `skills_run` or `skills_get` are rejected. `skills_run` and the `skill.invoke` message are interpreted by the engine; no step bypasses the gate, and a recorded confirmation never carries into a replay. Each step is evaluated by the gate again (confirmations do not carry over), uses fresh `tool.call` wire ids, and is checked by the effect verifier; a denial, failure, contradicted/unknown mutating effect, loop or repeated uncertain write stops playback.

`notes_get` returns only the app note for the frontmost app (when `app` is given it must match the frontmost app case-insensitively; otherwise the call fails with `bad_arguments`). Notes are not returned when "Use app notes" is off, when the note has expired or when no note exists (`found: false`). The note text is framed as untrusted context and the engine prompt tells the model so; obvious secrets are redacted before storage. Each app's note is isolated; a note saved for one app is never returned for another. The response is capped at 1,200 characters.

`checkpoints_list` and `checkpoints_get` expose saved task checkpoint summaries only while "Save task checkpoints" is enabled in Settings › Memory; otherwise they return no items / `found: false`. Checkpoints contain a goal summary, completed and remaining step summaries, target app/title and timestamps — never raw speech, typed text, replies, screenshots or tool arguments. Checkpoints are redacted and capped; the model must read the screen and confirm the current state before continuing, and never repeats completed steps automatically.

### MCP configuration and tools

`mcp_call`, `mcp_servers` and `mcp_list_tools` read `~/Library/Application Support/Mac/mcp.json`:

```json
{"servers": {"name": {"command": "server-binary", "args": ["--stdio"], "env": {"KEY": "value"}, "timeoutMs": 10000, "disabled": false}}}
```

`command` is required. `args` is an array of strings; `env` maps names to strings; `timeoutMs` defaults to 10000 ms and is capped at 60000 ms (values ≤ 0 or non-numeric are rejected); `disabled` is a boolean and defaults to false. Any invalid entry rejects the whole file so a typo cannot launch the wrong command. `mcp_servers` never starts a server and exposes only the command's file name, argument count, environment variable names (never values) and the last call outcome. `mcp_list_tools` launches the configured server, lists at most 50 tools with sanitized descriptions and bounded input schemas, then disconnects. `mcp_call` starts the server, fails with `mcp_server_not_configured` when the named server is absent, verifies the tool is advertised and that `arguments` match its input schema (object type, required keys, property types, enums, array items and `additionalProperties: false`), calls it, and always disconnects. A disabled server or missing tool fails with `mcp_failed`; schema mismatches fail with `bad_arguments`. MCP failures map to `mcp_failed` with a safe message (no server content); text is capped at 16,000 characters. No persistent connection is kept, so `mcp_servers` reports `connected: false` and the outcome of the last launch. Mac does not open a network listener; an inbound client interface is a separate future opt-in design that must first resolve the one-process rule and provide explicit ownership, stop and revocation.

## Safety gate

The engine checks every `tool.call` before it is emitted. Rules live in `engine/src/gate.zig`:

- **deny** (hard, no confirmation): catastrophic shell commands (`rm -rf /`, `rm -rf ~`, `sudo rm`, `mkfs`, `dd … of=/dev/…`, `diskutil eraseDisk`, fork bombs).
- **deny** `ui_click`, `ui_press` and the state-aware controls (`ui_toggle`, `ui_select`, `ui_expand`, `ui_collapse`) unless the target resolves to a labeled control in the latest screen read.
- **deny** `browser_click`, `browser_focus`, `browser_select` and `browser_type` with a `ref` unless that ref resolves to an element from the latest successful `browser_snapshot`; a successful browser action or failed browser read clears the browser element map, so old refs are denied until a fresh snapshot.
- **deny** `overlay_annotate` without an `action`, or with a `target` that does not resolve to an element from the latest screen read.
- **ask** (send `confirm`, wait for `permission.decision`):
  - every `shell_run` call;
  - every `mcp_call` call (runs a user-configured external tool; the reason names the tool and server);
  - `ui_click` / `ui_press` and the state-aware controls (`ui_toggle`, `ui_select`, `ui_expand`, `ui_collapse`) whose target element's title matches send, delete, remove, buy, purchase, pay, confirm, allow, continue or submit (whole words, case-insensitive), or, for `ui_select`, whose chosen `option` text matches the same words;
  - `ui_set_value` or `ui_type` into an element whose title matches password, passcode, secret, token or key;
  - `ui_type` with `enter: true` (Return may send or submit);
  - `file_copy` (copy, move or replace files);
  - `browser_click` or `browser_select` whose element name matches the same send/delete/remove/buy/purchase/pay/confirm/allow/continue/submit words, or targets a secure/protected browser element;
  - `browser_type` into a browser element whose name matches password, passcode, secret, token or key, or whose snapshot marks it secure/protected. The extension still refuses protected fields with `protected_field`.
  - `overlay_annotate` with action `remove`, `cut` or `copy` (removing annotations or replacing the clipboard).
- **allow**: everything else, including screen memory recall, screen zoom, context digest, browser bridge tools without targeted refs (`browser_snapshot`, `browser_scroll`, `browser_wait`, `browser_status`, `browser_tabs`, `browser_tab_select`), `browser_focus` on ordinary controls, `browser_type` without a ref, native control tools that pass the labeled-target rule, app and window tools, file tools other than `file_copy`, gestures and overlays (including `overlay_annotate` add/update/select/move/list), skills listing, `skills_get`, `notes_get`, `skills_run` (each inner skill step is gated again), app note lookup, checkpoint summaries and MCP server/tool discovery. Each step of a skill replay is evaluated individually, so `mcp_call`, `shell_run` and dangerous controls still ask.
- **deny**: any action name not in the catalog (including unknown consequential actions) is refused as a prohibited interaction.

`confirm` denial adds a `tool.result` error with `error: "declined_by_user"` and the turn continues. Gate denials never dispatch a `tool.call`.

## Verification

The engine infers the expected effect of each validated tool call from the tool and its arguments (`engine/src/verify.zig`) and tracks per-action state `pending`, `verified`, `contradicted` or `unknown`:

- Read tools need no effect evidence; ordinary informational replies remain allowed without desktop evidence.
- Structured `effect`/`evidence` from `tool.result` wins. Without it, `changed: false` on a mutating action is `contradicted`; `changed: true` is `verified` (except submissions); tool-specific structured results (shell exit code, `frontmost`, `focused`, `ok`, `selected`, `opened`, `moved`, `set`, window geometry) are used when present; otherwise the effect is `unknown`.
- Evidence preference is `ax_value`/`selection`, then `window`, then `visual`. A visual change or changed frame alone cannot verify a submission (`ui_type` with `enter`, `ui_keys` with return/enter, or clicking/pressing a send/delete/buy/confirm/submit control); an explicit verified claim with only visual evidence is downgraded to `unknown`.
- A mutating call whose result was `unknown` (dispatch sent) is never replayed until resolved; re-issuing the same call is blocked with `error: "uncertain_write"`. A contradicted call is blocked until a fresh observation.
- A succeeded `screen_read`/`browser_snapshot` after an unresolved non-submission action compares semantic state (ignoring `#N` ids and coordinates); a different state verifies the action once ("slow change"), a repeated state does not.
- **Final claims:** when the model replies with text and no tool calls while the last mutating action is `contradicted` or `unknown`, the engine does not finish `ok`. It consumes its one bounded re-observe: it emits a `screen_read` `tool.call`, updates the conversation, adds a correction note and lets the model try once more. If the last mutating action is still unresolved, the turn ends with `notice` code `unverified`, `turn.done: failed` and no successful `say`. A final claim cannot override missing evidence.
- **Loops:** repeated semantic screen states (ignoring changed ids/coordinates), including an alternating two-screen A B A B cycle or the same semantic state three times in the recent window, stop the turn with `notice` code `loop_detected` and `turn.done: failed`.

## Local routing

Unambiguous, fully consumed commands resolve locally in `engine/src/local_router.zig` without any provider call:

- open an app (`open`, `launch`, `start`, `switch to`, `go to`, `bring up` + an installed app name from `configure.apps`);
- focus a window (`focus` + app name);
- scroll (`scroll up/down/left/right [a bit|a lot|N]`; `scroll again`/`scroll more` uses the last verified scroll target);
- point only (`point to/out/at`, `show me`, `where is`, `highlight` + a visible control title or unique prefix) → `cursor_point` only; point requests never emit `app_open` or `window_focus`;
- simple navigation (`go back` → `cmd+[`, `go forward` → `cmd+]`, `reload`/`refresh` → `cmd+r`, `next tab`/`previous tab`);
- minimal app controls (`click`/`press`/`select`/`turn on`/`turn off`/`enable`/`disable`/`toggle`/`check`/`uncheck` + a uniquely matched visible control title) → `ui_press` on its `#N` id.

Ambiguity (two similar apps or controls) emits `notice` code `clarify` with a question and no action. Mixed instructions (for example "open Notes and type hello") are never partially resolved as local commands; they go to the model. Local plans run through the same gate (`confirm` when required), step events, fresh wire ids and effect verification as model tool calls. An app already opened from a partial utterance is not opened again when the final request matches it.

## Intent preservation

- A goal record keeps verified steps, outstanding/stale pending work, target binding, draft state, denials and irreversible effects (`engine/session-ext/src/agenda.zig`).
- Corrections keep verified progress, mark pending steps stale and invalidate queued work immediately; completed edits are never undone by "scratch that".
- An interrupted write or denial blocks restart; `resume` requires a fresh `screen_read` before any action and stops if the screen cannot be read or the goal is unsafe.
- Compacted conversation summaries carry an intent revision and covered event range. A summary from an older intent revision is dropped/rejected, and newer events after its covered range stay verbatim.

## Engine behaviour summary

- A turn starts on `user.final`. The engine builds `system + history + user` for the provider, streams the reply, runs any tool calls one at a time (waiting for each `tool.result`), appends results and repeats until the model replies with text and no tool calls, or a limit is hit.
- Limits: 12 model calls and 24 tool calls per turn. An identical `name + arguments` call may not run twice in a row; a second repeat is blocked with `error: "repeated_call"`.
- On success: `say`, then `turn.done: ok`, then `state: listening` (if session open).
- On provider/config failure: `notice` with a code, `turn.done: failed`, then `state: listening`.
- On cancellation: `turn.done: cancelled`; stale provider output and late `tool.result` messages are ignored. A `tool.result` whose `turn`/`session_id` does not match the pending action is ignored.
- `screen_shot` tool results are converted to an image attachment for the next provider request; the raw `image_base64` is never put in text context.
- `skills_run` tool calls from the model run deterministic step playback and return a truthful summary/error to the model; `skill.invoke` from the app runs the same playback without a model.
