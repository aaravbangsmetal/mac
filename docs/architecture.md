# Architecture

Mac is two programs living in one process.

```
+---------------------------------------------------------------+
|  Mac Dev.app (Swift 6, SwiftUI + AppKit)                      |
|                                                               |
|  notch · overlay cursor · cards · settings · onboarding       |
|  tools: Accessibility, input, capture, OCR, clipboard, windows|
|  voice: microphone, speech recognition, levels                |
|  CoreBridge  ---- C ABI (include/mac_core.h) ----+            |
+--------------------------------------------------|------------+
                                                   |
+--------------------------------------------------v------------+
|  libmaccore.a (Zig 0.17)                                      |
|                                                               |
|  inbox/outbox JSON queues · session state machine             |
|  prompt + tool catalog · safety gate · task & verification    |
|  providers: OpenAI-compatible SSE, Anthropic, mock            |
|  HTTP client, JSON parser, trace ring                         |
+---------------------------------------------------------------+
```

## The rule

**The engine decides and the app does.**

- The engine knows what is in the conversation, what the model asked for, and whether the gate allows it. It has no window, no Accessibility handle, no microphone.
- The app knows how to read the screen, run a click, capture audio and draw the notch. It never chooses a model or interprets a model reply.
- Every crossing is a JSON message documented in [protocol](protocol.md).

If a feature needs both sides (for example `screen_read`), the split is always: the model requests the tool from the engine → the engine checks the gate and forwards `tool.call` → the app performs it and returns `tool.result` → the engine gives the result back to the model.

## Engine (`engine/`)

| File | Responsibility |
|---|---|
| `src/abi.zig` | Exports the C ABI; owns the worker thread and the event queue. |
| `src/protocol.zig` | Parses inbound messages, serialises outbound events. |
| `src/session.zig` | Turn lifecycle, cancellation, tool round trips, confirmations. |
| `src/providers/` | Provider chat request building + SSE parsing (`openai.zig`, `anthropic.zig`, `mock.zig`, `http.zig`). |
| `src/catalog.zig` | Tool definitions and argument schemas sent to providers. |
| `src/gate.zig` | Deterministic allow / ask / deny rules. |
| `src/prompt.zig` | System prompt. |
| `src/task.zig` | Step budget, repeated-call guard, finish checks. |
| `src/trace.zig` | Bounded in-memory trace (names/timings/codes only). |

## App (`apps/macos/`)

One Swift package with:

| Target | Responsibility |
|---|---|
| `CMacCore` | C header + linker flags for `libmaccore.a`. |
| `MacKit` | Everything except `@main`: `Shared`, `CoreBridge`, `Design`, `Notch`, `Overlay`, `Session`, `Tools`, `Voice`, `Settings`, `Onboarding`, `Updates`. |
| `MacApp` | Executable entry point (`@main`), app delegate, menu bar. |
| `MacAppTest` | Executable checks (`swift run mac-app-test`). |

## Threading

- **Engine worker**: one thread owns the session state machine; it blocks on provider streams and waits for `tool.result` with a generation check so cancellation can always unblock it.
- **Inbox/outbox**: mutex-protected queues. `mac_core_send` only copies and signals; it never waits on I/O.
- **App**: `CoreBridge` runs one background reader calling `mac_core_wait` and hands events to `@MainActor`. All UI, Accessibility and input work is on the main actor or a short-lived background task; nothing blocks the main thread.

## Lifecycle

```
idle --session.start--> listening --user.final--> thinking
   ^                        |                       |
   |                        |                tool calls (acting)
   |                        |                       |
   +------ session.stop ----+------ turn.done -----+--- say
```

Cancellation (`user.interrupt`, `session.stop`, or a new `user.final` while busy) bumps a generation counter. Any in-flight provider read or pending `tool.result` check sees the new generation and exits without emitting stale events.

## Failure handling

Provider, network and config failures become `notice` messages with a stable code (`missing_key`, `bad_config`, `provider_error`, `timeout`, `unreachable`, `max_steps`, `cancelled`) and a short human message. The engine always emits `turn.done` and returns to `listening` (or `idle` if the session was stopped). It never dies silently.

## Single process

No helper daemons, no local HTTP server, no Python or Node runtime in the product. The Zig engine is linked statically into the app binary.
