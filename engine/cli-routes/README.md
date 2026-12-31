# mac_cli_routes

Zig package behind Mac's CLI-provider routes: protocol
codecs for the codex app-server, Claude stream-json and ACP (Agent Client
Protocol) routes, provider model-list parsing, and routing/retry/fallback
policy. It also provides a stdio transport for a user-selected Codex
executable. The engine dispatcher does not start CLI routes yet.

Minimum Zig version: 0.17.1. Module name: `cli_routes` (root `src/root.zig`).

```sh
zig build test      # run all tests
zig build           # compile the library module
zig fmt --check .
```

## Modules

| Module | Responsibility |
|---|---|
| `cli_event.zig` | Shared `CliEvent` union (`text_delta`, `tool_call`, `tool_result`, `turn_done`, `error_code`, `ignored`), `mergeText`, and `LineBuffer` for turning arbitrary stream chunks into lines (`\n` / `\r\n`, 4 MB cap, `error.LineTooLong` in stream order). |
| `routing.zig` | Pure policy: `onFailure` (retry/backoff, one fallback switch, protocol error codes), `selectModel` (fast/smart by request kind and failed tools), `shouldEscalate`, `effortFor`, `RetryPolicy`, `Route`, `Effort`, `RequestKind`, `FailureKind`, `Action`. |
| `discovery.zig` | Parses OpenAI-compatible and Anthropic model lists into sorted, deduped, capped (500) `ModelInfo` arrays; `parseModels`, `findByPrefix`, `defaultSorted`, `freeModels`. |
| `codex_protocol.zig` | JSON-RPC builders (`encodeRequest`, `encodeNotification`, `encodeInitialize`, `encodeThreadStart`, `encodeUserTurn`) and `normalizeLine` → `CliEvent`. |
| `stdio_transport.zig` | Worker-owned child process and bounded line I/O with a supplied directory and environment. Runs the selected executable directly and discards stderr. |
| `claude_stream.zig` | `encodeUserMessage`, `ClaudeEvent`, `parseLine`, `parseLineInto` (all blocks of a line), `toCliEvent`. |
| `acp.zig` | `encodeInitialize`, `encodeSessionNew`, `encodeSessionPrompt`, `encodePermissionResponse`, `encodePermissionSelected`, `encodeCancel`; `AcpEvent`, `parseLine`, `toCliEvent`. |
| `json_util.zig` | Internal JSON helpers shared by the codecs (not part of the public surface). |

### Event ownership

Parsers take an allocator and return events whose strings are owned by that
allocator. Use an arena per line, or call `free(alloc)` on the returned event.
`toCliEvent` mappings borrow slices from their input event; free the source
event only after the mapped `CliEvent` is done. Returned error codes are
protocol codes or numeric JSON-RPC codes; provider error messages and model
content are never folded into codes.

### LineBuffer

`LineBuffer` is a small state machine with no I/O:

```zig
var lb: cli_routes.LineBuffer = .{};
defer lb.deinit(alloc);
try lb.append(alloc, chunk);            // any chunking; only fails on OOM
while (lb.nextLine(alloc)) |maybe| {
    const line = maybe catch |err| switch (err) {
        error.LineTooLong => continue,  // overlong line was dropped in order
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer alloc.free(line);
    const event = try codex.normalizeLine(alloc, line);
    defer event.free(alloc);
    // dispatch event
}
// at EOF: _ = try lb.flush(alloc);
```

## How the engine should use this package

1. **Route selection** (`routing.zig`)
   - Classify each user turn as `quick_action`, `standard` or `complex_plan`.
   - `selectModel(kind, fast_model, smart_model, failed_tools_in_turn)` picks
     the model for the next model call; `shouldEscalate(failed_tools,
     repeated_calls, turn_tokens)` decides when a standard turn moves to the
     smart model (2 failed tools, any repeated call, or >12,000 turn tokens).
     `effortFor(kind)` gives a low/medium/high hint.
   - On a request failure classify it into `FailureKind` and call
     `onFailure(kind, retries_so_far, emitted_any, fallback_available, policy)`:
     - `retry_after_ms` → sleep and retry the same route, incrementing
       `attempt`;
     - `switch_fallback` → send the request to the fallback route; this happens
       at most once per request (the caller must pass `fallback_available =
       false` on the second route);
     - `fail` → emit the protocol `notice` with the returned code.
     - Once any output has been emitted (`emitted_any = true`) or the request
       was cancelled, `onFailure` always fails; never retry after emission.
2. **Discovery** (`discovery.zig`)
   - Fetch the provider's model list endpoint, call
     `parseModels(.openai_compatible, alloc, body)` or `.anthropic`, use
     `defaultSorted` to put the configured default first, and release with
     `freeModels`. Do not hardcode model names in the engine.
3. **CLI transports**
   - After the user selects the Codex route, use
     `StdioTransport.startCodex` with the absolute executable path and
     route-specific environment. Use `send` and `receive` on the engine
     worker. Cancel and join pending I/O before calling `deinit`.
   - **codex app-server route**: send `encodeInitialize(alloc, 1)`, wait
     for the matching successful response, and send
     `encodeNotification(alloc, "initialized", null)`. Start or resume a
     thread, then send `encodeUserTurn(alloc, id, thread_id, text)`. Match
     acknowledgement IDs and terminal notification thread/turn IDs in the
     transport. `codex_protocol.normalizeLine` ends a turn only when the
     completion notification reports its terminal status.
     Tool telemetry can describe actions the server already ran. Only
     requests for Mac-owned tools can enter the engine gate as new calls.
   - **Claude stream-json route**: send `encodeUserMessage(alloc, text)` + `\n`
     per turn and use `claude_stream.parseLineInto` because one assistant line
     may contain both text and tool-use blocks. Capture the session id from
     `.init` and map the remaining events.
   - **opencode ACP route**: send `encodeInitialize`, then `encodeSessionNew`
     and remember `result.sessionId`; per turn send `encodeSessionPrompt`.
     A `permission_request` event must be answered with
     `encodePermissionResponse` only after the engine's safety gate / user
     confirmation decides; `session/cancel` is sent with `encodeCancel`. Use
     `toCliEvent` for the final `tool_call_update` → `tool_result` mapping and
     stream `agent_text` as `say.delta`.
   - **Still to connect**: route restart and exit handling, request deadlines,
     JSON-RPC request-id correlation, retry/backoff timers, key/environment
     handling (keys stay in engine memory and are passed only to the route that
     owns them), logging policy (IDs and error codes only), and mapping
     `CliEvent` into session state, `tool.call`, `confirm` and `say.delta`
     protocol messages.

## Limitations

- Codecs recognise protocol messages heuristically from field/method naming
  and deliberately ignore unknown methods, item types and update kinds so new
  agent versions do not break the stream; anything meaningful that is ignored
  shows up as `.ignored`.
- `acp.zig` supports the minimal client surface needed here (no fs/terminal
  handlers are answered; client capabilities advertise read-only fs and no
  terminal). Only `allow_once`, `reject_once` and `cancel` permission outcomes
  have helpers.
- `LineBuffer` caps a single line at 4 MB; longer lines are dropped and
  reported as `error.LineTooLong` rather than buffered.
- The transport has no request dispatcher or timeout policy. Its caller owns
  turn correlation, cancellation deadlines and permission routing.
