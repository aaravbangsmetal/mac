# session-ext

Pure Zig state machines the engine worker calls from `session.zig` for
session extensions: partial-transcript steering and early actions, a task
agenda, context compaction policy, semantic wait tuning and in-memory context
notes. Nothing here does I/O, sleeps, talks to a provider or touches the
screen; the engine decides and the app acts.

Package: `mac_session_ext`, module `session_ext` (rooted at `src/root.zig`),
Zig 0.17.1. No libc, no allocations beyond the caller's allocator.

## Modules

### `early.zig` — early actions and steering

- `parseEarlyActions(text, out, alloc)` appends `EarlyAction`s parsed from a
  partial or final transcript to `out` (an unmanaged `std.ArrayList(EarlyAction)`).
  - `open_app`: "open|launch|start|bring up|switch to|go to <name>" at the
    start of a clause (start of text, or after `and`, `then`, a comma or
    sentence punctuation, optionally after polite lead-ins such as
    "please", "can you"). Names are 1–4 non-stopword words. A name is only
    emitted when a boundary proves it ended: a connector, punctuation, a
    following stopword, or the end of the text. If the text ends in a
    trailing space after a name, or the name is a short one-word ending that
    may still be a prefix, the parser waits (false negatives are preferred
    over false positives).
  - `arrange_window`: "maximize|minimize|center|full screen [this window|it|<app>]",
    "move [it|this window|the window|<app>] to the (left|right|top|bottom)
    half|side|corner" and "<app> to the left/right/top/bottom half|side|corner".
    Position values match `window_arrange` in `docs/protocol.md`.
  - Hypothetical prefixes ("if ", "when ", "can you tell me how to ",
    "what does ", "how do i ", …) suppress every early action for that text.
  - **Ownership:** all strings in returned actions borrow `text`. Keep the
    input buffer alive while actions are in use. `alloc` is used only for a
    temporary token list (freed before return) and for growing `out`. The
    caller owns `out` and calls `out.deinit(alloc)`.
- `nextSteer(partial, last_sent, new_words, ms_since_emit)` returns the
  trimmed partial when it differs from `last_sent`, is at least 2 bytes,
  at least 250 ms have passed since the last steer, and either at least 3 new
  words were spoken or the partial ends in `.` `?` `!` `,`. Otherwise null.
  The returned slice borrows `partial`. The caller tracks `last_sent` (the
  previous return value), `new_words` (words added since the last steer) and
  `ms_since_emit`.
- `queueFollowUp(text)` recognises a leading "after that, X", "then X",
  "queue X" or "also X" (case-insensitive) and returns `X` trimmed, or null
  when there is no such prefix or no payload. The slice borrows `text`.
- `TurnGeneration`: `bump()` returns the next generation (`value +% 1`);
  `isCurrent(seen)` compares the current `value` with a captured one.

### `agenda.zig` — task stack

- `TaskAgenda.init(alloc)` / `deinit()`. Bounded to 16 tasks
  (`max_tasks`); `pushGoal(text)` copies the goal and returns its id, or
  `error.TooManyTasks` without mutating state when full.
- `pushGoal` makes the new task active and pauses the previous active task.
  `active()` returns `?Task` (goal borrowed from the agenda).
  `pausedCount()` counts paused tasks.
- `completeActive()`, `cancelActive()` and `scratchThat()` drop the active
  task and resume the most recently paused one (`scratchThat` is the voice
  command alias; all three are no-ops on an empty agenda).
- `dropMostRecentPaused()` removes the newest paused task only.
  `clear()` drops and frees everything; ids stay monotonic.
- `allActiveAndPaused(alloc)` returns a caller-owned slice of `Task` copies
  (oldest first, active last); goal strings remain owned by the agenda.

### `compaction.zig` — context compaction policy

- `MessageMeta` describes one history message (`role`, `approx_tokens`,
  `has_tool_call`, `has_tool_result`, `has_image`). Image messages weigh
  `2×` via `effectiveTokens`.
- `plan(messages, budget_tokens, watermark_percent)` returns a `Plan`.
  `watermark_percent == 0` means the default 70; values above 100 clamp to
  100. Compaction triggers when the weighted estimate is `>= budget * wm / 100`.
  - Leading system messages are never summarized. A system message that
    appears later also moves the boundary before it.
  - Tiny conversations (4 or fewer non-system messages) are never compacted.
  - When compacting, the tail always keeps at least the last 2 non-system
    messages and the latest user message, and never splits an assistant
    tool-call message (or run of calls) from the tool-result message(s) that
    follow it: the boundary moves earlier so the whole exchange stays in the
    tail. If that leaves no prefix, the plan does not compact.
  - `summarize_prefix + keep_tail == non-system message count`;
    `keep_tail` includes system messages that end up in the tail region.
  - Because the latest user message is always kept, a single long turn with
    one old user message at the front is not compacted by this policy.
- `messageCountToKeep(messages, plan)` is the number of messages to keep
  verbatim from the end (`messages.len` when not compacting, clamped
  `keep_tail` otherwise).
- `shouldPrepare(summary_ready, plan)` is true when a summary must be
  produced before the next request.
- `RollingSummary` holds saturating counters (`noteTurn`,
  `turns_folded`, `user_chars_folded`, `tools_folded`, `clear`).

### `wait.zig` — semantic wait policy

- `WaitSpec`, `WaitKind { text_present, text_absent, settle, fixed }`,
  `WaitOutcome { satisfied, timed_out, cancelled }`.
- `parseSpec(expect_text, timeout_ms, waited_ms)`: non-blank `expect_text`
  selects `text_present` (text borrows the argument); otherwise `fixed`.
  `timeout_ms` clamps to 100..15000 (default 3000; a fixed wait without
  `timeout_ms` uses `waited_ms` as its delay, clamped). `waited_ms` (the
  tool's `ms` argument) seeds `poll_ms`, clamped to 50..1000 (default 200).
- `nextDelay(elapsed_ms, poll_ms)`: `poll_ms` until one poll interval has
  elapsed, then `2 * poll_ms` for every later poll (saturating). The engine
  should sleep `min(nextDelay, timeout_ms - elapsed)`.
- `outcome(elapsed_ms, timeout_ms, matched)`: `true` → satisfied (even after
  timeout); `false` → timed_out at/after timeout else cancelled; `null`
  (fixed/no observation) → satisfied at/after timeout else cancelled.

### `context.zig` — in-memory context notes

- `ContextNotes.init()` creates a fixed-capacity (32 entries) store keyed by
  `(NoteKind, key)`. Keys are trimmed and ASCII-lowercased; duplicate keys
  overwrite in place.
- `put(kind, key, text)` copies into inline buffers (keys ≤ 64 bytes, texts
  ≤ 192 bytes, truncated at a UTF-8 boundary). `get(kind, key)` returns a
  borrowed slice and refreshes recency; `peek` does not refresh.
  `remove`, `clear`, `count`. When full, the least recently used entry is
  evicted. No heap allocations; valid returned slices only until the next
  mutation.

## Wiring into the engine

`engine/build.zig.zon` adds the nested package as a path dependency:

```zig
.dependencies = .{
    .mac_session_ext = .{ .path = "session-ext" },
},
```

`engine/build.zig` exposes its module to the engine module:

```zig
const session_ext = b.dependency("mac_session_ext", .{
    .target = target,
    .optimize = optimize,
}).module("session_ext");
// add to the engine module's imports:
// .{ .name = "session_ext", .module = session_ext }
```

Then in `engine/src/session.zig`:

```zig
const session_ext = @import("session_ext");
const early = session_ext.early;
const agenda = session_ext.agenda;
const compaction = session_ext.compaction;
const wait = session_ext.wait;
const context = session_ext.context;
```

## Runtime integration

The session uses `early.TurnGeneration` for cancellation and runs the
compaction policy before each provider request, after all results for the
previous tool batch have arrived. It estimates request size from text, tool
arguments, attachments, the system prompt and the tool catalog. Routes do
not report their context window through `configure`, so the session uses a
16,384-token estimate budget and the policy's default 70% watermark.

Compaction replaces the eligible prefix with up to 4 KiB of quoted historical
excerpts. The newest excerpts carry forward across compactions. The retained
messages and their attachments are copied verbatim. If preparing the
replacement fails, the worker uses its original history. Only a successful
turn publishes its conversation, and `session.stop` clears it.

## Other integration points

- **On `user.partial`** (while a session is listening or a turn is running):
  - Count newly added words and time since the last steer. If a turn is
    active, call `early.nextSteer(partial, last_sent, new_words, ms)` and
    steer the returned sentence into that turn (store it as `last_sent`).
  - Call `early.parseEarlyActions(partial, &actions, alloc)` and issue
    `tool.call` for actions not already performed this turn (`open_app` →
    `app_open {"name": ...}`; `arrange_window` → `window_arrange
    {"position": ..., "app"?: ...}`). These go through the same generation
    check and gate as model-requested calls; they need no model call. Clear
    `actions` after converting them; it borrows the partial text.
  - When a turn is active, call `early.queueFollowUp(partial)` (on the final
    text too); if non-null, stash the remainder as the next turn's request
    (after the current one completes) instead of starting a new turn.
- **Agenda**:
  - `pushGoal(final_text)` when a new request arrives while a task is
    active (pausing it) or when a task starts.
  - `completeActive()` on `turn.done: ok` / `failed` for that task.
  - Map voice commands in the final text: "stop"/"cancel"/"never mind" →
    `cancelActive()`; "scratch that" → `scratchThat()`; optionally
    "drop queued" → `dropMostRecentPaused()`. Use `active()` to pick the
    goal/id for the next turn. `clear()` on `session.stop`.
- **Wait tool**: convert `wait` arguments `{ms, expect_text, timeout_ms}`
  with `wait.parseSpec(expect_text, timeout_ms, ms)`. Loop: read the screen,
  decide `matched`, call `wait.outcome(elapsed, spec.timeout_ms, matched)`;
  if still running, sleep `min(wait.nextDelay(elapsed, spec.poll_ms),
  spec.timeout_ms - elapsed)` and poll again. Report `matched` for
  `text_present` waits and `{ "waited_ms": elapsed }` in the tool result.
- **Context notes**: keep one `ContextNotes` per session (`clear()` on
  `session.stop`); `put` app/window/fact notes from tool results and `get`
  them when enriching the prompt or resolving references. Memory only.

## Checks

```
zig build test
zig fmt --check .
```
