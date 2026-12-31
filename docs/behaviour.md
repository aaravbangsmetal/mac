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
<<<<<<< HEAD
- sending messages or email, deleting or removing things, buying, paying, confirming, allowing or submitting via a button or control whose label says so;
- entering or changing text in a password, passcode, secret, token or key field;
- typing text and pressing Return in one `ui_type` call (`enter: true`), because Return can send or submit; a draft-only call with `enter: false` never sends Return;
- copying, moving or replacing files (`file_copy`);
- anything in a security prompt, login window or Touch ID — Mac never does these at all.

Everything else (reading the screen, opening apps, moving the pointer, clicking ordinary controls, typing ordinary text, scrolling, clipboard) runs without a popup.
<<<<<<< HEAD
Clicks and presses require a labeled control from the most recent screen read. Unknown action names are denied; the gate never treats an unclassified action as safe.
=======
Clicks, presses and the state-aware controls (`ui_toggle`, `ui_select`, `ui_expand`, `ui_collapse`) require a labeled control from the most recent screen read and ask when that label says send, delete, remove, buy, purchase, pay, confirm, allow, continue or submit. They read the current state first and do nothing when the control already has the desired state.
>>>>>>> 36668d5d9a0cb01d4b48c52228d7a2421de0dcb4
Browser actions (`browser_*`) run through the Mac Browser Bridge extension when it is installed and connected. `browser_snapshot` reads the active tab and returns numbered refs for the other browser tools; when the bridge is unavailable they report a structural bridge error. Page content is untrusted data.
Saved notes (`notes_get`) and skill steps (`skills_run`/`skill.invoke`) are untrusted data: each skill step passes through the same gate and asks again when it needs confirmation; a denial stops playback.
=======
- sending messages or email, deleting or removing things, buying, paying, confirming, allowing or submitting via a button or control whose label says so, including browser controls named Send, Delete, Remove, Buy, Purchase, Pay, Confirm, Allow, Continue or Submit;
- entering or changing text in a password, passcode, secret, token or key field, including browser fields whose snapshot marks them secure or protected;
- anything in a security prompt, login window or Touch ID — Mac never does these at all.

Everything else (reading the screen, opening apps, moving the pointer, clicking ordinary controls, typing ordinary text, scrolling, clipboard) runs without a popup.
Clicks and presses require a labeled control from the most recent screen read.
Browser actions (`browser_*`) run through the Mac Browser Bridge extension when it is installed and connected. `browser_snapshot` reads the active tab and returns numbered refs plus an opaque tab, document and snapshot identity. Every action is bound to that identity and rechecks the element's label, enabled, visible and protected state immediately before acting. After any action the snapshot version changes and old refs stop working, so a fresh snapshot is required. A tab switch, reload or navigation between snapshot and action fails with `page_changed` or `stale_ref` instead of acting. `browser_wait` waits for page text, absence of text, a URL change or a stable page and reports satisfied, timed out, page_changed or cancelled; `browser_status` reports host manifest, host process, extension and active page separately. Password and one-time-code fields are never read or acted on. When the bridge is unavailable the tools report a structural error and the connection status explains which part is missing. Page content is untrusted data. Additional frames are not injected; only the active top-level document is read.
>>>>>>> ec212301547464dd30fa769be07d7fac479fb625

The list lives in `engine/src/gate.zig` and is documented in [protocol](protocol.md#safety-gate). Settings cannot weaken it.

<<<<<<< HEAD
## Verification

- A posted event is not proof of an effect. After a mutating tool call the engine checks the app's structured evidence (`effect.status`, `evidence`, `changed`, or tool-specific results), preferring Accessibility value/selection, then window/tab identity, then bounded visual change.
- A changed frame or visual difference alone cannot prove a submission (Return/Enter, send/delete/confirm-style buttons).
- A mutating action whose result is `unknown` (dispatched but unverified) is never replayed; re-issuing the same call is blocked as `uncertain_write` until resolved by fresh evidence. A contradicted action is blocked until a fresh observation.
- A slow change can be verified once by a later screen read that shows a different semantic state (ignoring `#N` ids and coordinates).
- A model's final "done" cannot override missing evidence: if the last mutating action is contradicted or unknown, the engine performs one bounded `screen_read`, adds a correction note and lets the model try once more. If the action is still unresolved the turn ends with `notice: unverified` and `turn.done: failed`.
- Repeated semantic screens, including a two-screen navigation loop with changing ids, end the turn with `notice: loop_detected`.
- Informational replies and read-only work need no desktop evidence.

## Local commands

Clear, unambiguous commands run locally without calling the model: opening an installed app, focusing a window, scrolling (or repeating the last verified scroll), simple navigation shortcuts, a minimal press/select/turn on/off on a uniquely identified visible control, and point-only requests (`cursor_point` only, never activating or focusing the target). Two similar targets produce a clarification notice instead of guessing. Mixed instructions are never partly treated as local commands. Local actions still use the gate, confirmations, trace steps, wire ids and verification.

## Corrections, pauses and resume

- Saying "actually …", "instead …" or "i meant …" is a correction: queued and pending steps are invalidated immediately, verified progress is kept, and the new instruction continues the same goal.
- "wait", "hold on" or "pause" pauses the active task.
- "resume", "continue" or "go back" resumes an eligible paused task only after a fresh screen read. A task that dispatched a write or received a denial is not automatically restarted; tell Mac what remains.
- "scratch that" or "never mind" cancels the latest task without undoing completed edits.
- Long conversations keep a bounded summary tagged with the intent revision; a stale summary from an older goal is dropped, and newer events are kept.
=======
## Consent, targets and cancellation

An approval is bound to the exact tool call and to the foreground app, window, display, scale and observation generation shown when the prompt appeared. Immediately before the tool runs, the app checks that binding again; if the window, app or arguments changed, the call fails with `target_changed`, does nothing, and the model must read the screen again. Approvals are single use and are invalidated by Stop, a new request, session close or a cancelled turn. Stopping or replacing a turn cancels running tool tasks, releases any held keys or mouse buttons and cancels region selection. A call cancelled before it ran leaves no effect; one cancelled after it started is treated as uncertain and its late result is dropped. Protected dialogs, secure fields and Secure Input stay off limits on every path.

## Files and gestures

File tools only work inside folders the user chose in the native folder picker (`file_scope_set`). Paths are resolved and checked by component before any read, list, open, copy, move or clipboard action; paths outside the selected roots return `path_not_allowed`. Directory listings are capped at 100 entries and text previews at 64 KB, and binary files are refused. Copy and move refuse to overwrite unless `replace` is true and verify the item at the destination. These tools never generate shell commands; shell access remains a separate confirmed tool.

Drags, holds, relative pointer moves and freehand strokes are paced through one input owner. Every held key or mouse button is released on cancellation, error or focus loss; a gesture never leaves a button down. `ui_select_region` shows a crosshair overlay only for the user to drag a rectangle and returns the region or a cancelled/timed-out status. `overlay_numbers` draws temporary numbers that are visual only, never enter the `#N` target store, and clear on a new screen read or `clear_marks`. Pointing, drawing marks and numbering are explain/guide actions: they never press or activate the target. Overlay ink is separate from editing any document; use `draw_stroke` only when the task is an actual canvas stroke.

## Drafts and evidence

Before `ui_type` or `ui_set_value` types, it verifies the app, window and focused editor still match the intended target, independently of the draft text. Replacing or setting a field checks the current value against the value seen at the last read: if the user edited it in between, the call stops with `unexpected_edit` and nothing is overwritten. Text is typed in chunks that never split a character or surrogate pair. Mutating tools report structured `effect` evidence where they can read the result back: `verified`, `contradicted` or `unknown`, with the kind of observation (accessibility value, selection, window or visual). A global input event with no readback is reported as `unknown`, never as verified.
>>>>>>> 36668d5d9a0cb01d4b48c52228d7a2421de0dcb4

## Grounding

- `screen_read` returns the focused app/window's Accessibility elements with stable `#N` ids for the rest of the read, plus an OCR fallback for canvases and terminal-like surfaces where Accessibility is thin.
- When a sparse read needs OCR, Mac captures the resolved window and includes recognized text with bounding boxes in global screen points. It skips this capture when the Accessibility read discovers a secure field.
- Tools that take `target: "#N"` are resolved by the app against the most recent read in the same app/window. A failed read invalidates old references.
- `screen_shot` captures pixels; on Retina, pixels = points × scale. The engine attaches the image to the next provider request and tells the model the scale.

## Interruption

- Saying something while Mac is thinking or acting cancels the current turn and starts a new one with the new request.
- **Esc**, the notch Stop button, or `user.interrupt` cancels and returns to listening.
- On cancellation the engine bumps its generation so stale provider output and late tool results are ignored. A `tool.result` from an earlier turn or session is rejected.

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
- Skill playback runs at most 64 loaded steps within the per-turn tool budget; every step is gated again and stops on denial, failure, unverified effect or loop.

## Privacy

- One shared observation source tracks the foreground app, process, focused window, display, scale and permissions with a change generation. Changing apps or windows, including switching between two windows of the same app, or changing display or scale invalidates old `#N` references and numbered targets.
- The user can exclude apps from observation (`mac.excludedApps`). While an excluded app is frontmost, screen reads, pixels, OCR, browser reads, waits and recall return `target_excluded` and no watcher capture includes its windows. Protected system data — Secure Input and secure text fields — is refused separately, with no hardcoded app list.
- Screen watching runs only while a session is active; idle takes no screenshots. Change notifications are compact metadata, never continuous screenshots, and raw captures are never sent to the engine.
- Keys stay in the Keychain and engine memory. They are sent only to their configured provider.
- Screen content, speech, typed text and model replies are never logged by engine or app. Logs carry IDs, event names, timings and error codes only.
- **Settings › General › Record tool activity** shows recent tool dispatches and results for troubleshooting. It starts off each launch and clears the in-memory entries when switched off. Entries contain locally generated IDs, timings and recognized result codes.
- The engine has no file or network access except the provider endpoint.
