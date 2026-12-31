# Phases

Each item is a mergeable PR with tests. `[x]` means merged and verified by `scripts/check`.

## Phase 0 — The foundation

- [ ] **P0.1 Zig engine.** C ABI (`include/mac_core.h`), inbox/outbox queues, worker thread, protocol parser/serialiser, session state machine, cancellation and generation guard. Tests.
- [ ] **P0.2 Tool catalog, prompt and safety gate.** Tool definitions, system prompt, deterministic allow/ask/deny gate, step/loop limits. Tests.
- [ ] **P0.3 Providers.** OpenAI-compatible streaming (SSE, tool calls), Anthropic streaming, mock provider, HTTP client with HTTPS-only remote base URLs. Tests for SSE parsing and request building.
- [ ] **P0.4 Native app shell.** Swift package, `CMacCore` bridge, `CoreClient`, app entry, `NSStatusItem` menu bar, Carbon hotkey (⌃⌥), single instance, activation policy, notch `NSPanel` with `NotchShape` and spring motion, overlay cursor panel, `AppCoordinator` wiring engine events to UI and tool calls.
- [ ] **P0.5 macOS tools.** Accessibility reader with `#N` elements + store, OCR fallback (Vision), ScreenCaptureKit capture/zoom, CGEvent input (click, press, type, keys, focus, set value, scroll, move), apps/windows (NSWorkspace, CGWindowList, AX), clipboard, `wait`, `cursor_point`, `draw_text`, `draw_mark`, `shell_run` with safe execution. Tool registry.
- [ ] **P0.6 Voice.** Microphone capture (AVAudioEngine), speech recognition partials/finals (Speech framework), live level meter, start/stop, permissions. Optional spoken answers (AVSpeechSynthesizer) off by default.
- [ ] **P0.7 Settings, onboarding and permissions.** Native Settings window (General, Brains, Voice, Permissions, About), Keychain key storage, permission checks/deep links, onboarding flow, design tokens.
- [ ] **P0.8 Scripts and CI.** `scripts/build-engine`, `scripts/dev`, `scripts/check`, `scripts/bundle`, `scripts/package`, GitHub Actions `check` workflow (macOS + Linux engine-only), docs are accurate.

## Phase 1 — Polish

- [ ] **P1.1 Interactive answer cards** with markdown, copy, close, hover-pause, scroll.
- [ ] **P1.2 Ink drawing** progressive hand-drawn strokes, adaptive polarity, labels.
- [ ] **P1.3 Notch confirmations** with keyboard focus and VoiceOver announcements.
- [ ] **P1.4 Typed input** window/menu command (Type to Mac) with live send.
- [ ] **P1.5 History and traces** in-memory timeline, export.
- [ ] **P1.6 Multi-display and Space behaviour** verification.

## Phase 2 — More capable

- [ ] **P2.1 Early action** on partial transcripts (open app/window before the sentence ends).
- [ ] **P2.2 Steering and barge-in** for live turns.
- [ ] **P2.3 Skills and routines** recorded and replayed through the same gate.
- [ ] **P2.4 Local screen memory** opt-in, encrypted, expiring.
- [ ] **P2.5 Browser DOM bridge** extension.
- [ ] **P2.6 More providers** (Codex CLI, Claude Code CLI, local speech models).

## Phase 3 — Release

- [ ] **P3.1 Sparkle auto-update**, signed and notarised release, appcast.
- [ ] **P3.2 Live evidence** — real-provider runs recorded in `docs/evidence.md`.
- [ ] **P3.3 Accessibility pass** — VoiceOver, keyboard-only, reduce motion.
