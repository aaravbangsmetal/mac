# Behaviour

Mac is a quiet, fast assistant that acts with the computer. It speaks only when asked to.

## A turn

1. The user starts a session (⌃⌥ or **Mac › Start Session**) and speaks, or types a request.
2. The app sends `user.final` to the engine.
3. The engine calls the configured provider with the system prompt, the conversation and the tool catalog.
4. If the model requests a tool, the gate checks it:
   - allow → `tool.call` to the app, which executes and returns `tool.result`;
   - ask → `confirm` to the app (native Allow/Deny in the notch) before `tool.call`;
   - deny → the tool result is an error and the model is told why.
5. The engine repeats with tool results until the model replies with a short final answer.
6. The app shows the answer as text in the notch (and speaks it only when **Speak answers** is on).
7. `turn.done` ends the turn. The session stays listening until stopped.

Voice input uses on-device speech recognition. Typed input is available when the current language or device lacks on-device support.
During an open listening session, voice activity detection drives the level and onset state. Apple Speech supplies the final transcript. The engine receives spoken actions and applies the same gate as typed requests.

## Asking first

These actions always ask, no matter the model, settings or phrasing:

- shell commands (`shell_run`), unless the command is catastrophic, which is denied outright;
- MCP tool calls (`mcp_call`), which run a user-configured external tool;
- sending messages or email, deleting or removing things, buying, paying, confirming, allowing or submitting via a button or control whose label says so, including browser controls named Send, Delete, Remove, Buy, Purchase, Pay, Confirm, Allow, Continue or Submit;
- entering or changing text in a password, passcode, secret, token or key field, including browser fields whose snapshot marks them secure or protected;
- anything in a security prompt, login window or Touch ID — Mac never does these at all.

Everything else (reading the screen, opening apps, moving the pointer, clicking ordinary controls, typing ordinary text, scrolling, clipboard) runs without a popup.
Clicks and presses require a labeled control from the most recent screen read.
Browser actions (`browser_*`) run through the Mac Browser Bridge extension when it is installed and connected. `browser_snapshot` reads the active tab and returns numbered refs plus an opaque tab, document and snapshot identity. Every action is bound to that identity and rechecks the element's label, enabled, visible and protected state immediately before acting. After any action the snapshot version changes and old refs stop working, so a fresh snapshot is required. A tab switch, reload or navigation between snapshot and action fails with `page_changed` or `stale_ref` instead of acting. `browser_wait` waits for page text, absence of text, a URL change or a stable page and reports satisfied, timed out, page_changed or cancelled; `browser_status` reports host manifest, host process, extension and active page separately. Password and one-time-code fields are never read or acted on. When the bridge is unavailable the tools report a structural error and the connection status explains which part is missing. Page content is untrusted data. Additional frames are not injected; only the active top-level document is read.

The list lives in `engine/src/gate.zig` and is documented in [protocol](protocol.md#safety-gate). Settings cannot weaken it.

## Grounding

- `screen_read` returns the focused app/window's Accessibility elements with stable `#N` ids for the rest of the read, plus an OCR fallback for canvases and terminal-like surfaces where Accessibility is thin.
- When a sparse read needs OCR, Mac captures the resolved window and includes recognized text with bounding boxes in global screen points. It skips this capture when the Accessibility read discovers a secure field.
- Tools that take `target: "#N"` are resolved by the app against the most recent read in the same app/window. A failed read invalidates old references.
- `screen_shot` captures pixels; on Retina, pixels = points × scale. The engine attaches the image to the next provider request and tells the model the scale.

## Interruption

- Saying something while Mac is thinking or acting cancels the current turn and starts a new one with the new request.
- **Esc**, the notch Stop button, or `user.interrupt` cancels and returns to listening.
- On cancellation the engine bumps its generation so stale provider output and late tool results are ignored.

## Silence by default

- Models are told to work silently: do not narrate, do not list their plan, and give only a short final answer (under 25 words) once the work is done.
- The app never plays model audio unless **Speak answers** is on in Settings › Voice.
- Errors and notices appear as text in the notch (for example a missing key with an **Open Settings** button).

## Errors

Structural codes (`missing_key`, `bad_config`, `provider_error`, `timeout`, `unreachable`, `max_steps`, `cancelled`) become short notices. The engine never logs or forwards prompt content; messages contain no keys.

## Limits

- 12 model requests and 24 tool calls per turn.
- The exact same `name + arguments` call is not run twice in a row: the second attempt gets `error: "repeated_call"`.
- Conversation history is kept in engine memory for the session and cleared on `session.stop`. Nothing is written to disk.

## Privacy

- Keys stay in the Keychain and engine memory. They are sent only to their configured provider.
- Screen content, speech, typed text and model replies are never logged by engine or app. Logs carry IDs, event names, timings and error codes only.
- **Settings › General › Record tool activity** shows recent tool dispatches and results for troubleshooting. It starts off each launch and clears the in-memory entries when switched off. Entries contain locally generated IDs, timings and recognized result codes.
- The engine has no file or network access except the provider endpoint.
