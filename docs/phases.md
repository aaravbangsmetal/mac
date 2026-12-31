# Phases

Each item is a mergeable PR with tests. `[x]` means the source path exists and
`scripts/check` covers it (Zig tests, `mac-app-test`, bundle checks and docs).
`[ ]` means missing or partial; the note names what is still unverified,
live-only or owned by a later change. Live measurements and manual validation
belong in [evidence](evidence.md) and are never implied by a check mark.

## Phase 0 — The foundation

- [x] **P0.1 Zig engine.** C ABI (`include/mac_core.h`), inbox/outbox queues, worker thread, protocol parser/serialiser, session state machine, cancellation and generation guard. Tests in `engine/src/tests.zig`.
- [x] **P0.2 Tool catalog, prompt and safety gate.** Tool definitions, system prompt, deterministic allow/ask/deny gate, step/loop limits. Tests.
- [x] **P0.3 Providers.** OpenAI-compatible streaming (SSE, tool calls), Anthropic streaming, mock provider, HTTP client with HTTPS-only remote base URLs. Tests for SSE parsing and request building.
- [x] **P0.4 Native app shell.** Swift package, `CMacCore` bridge, `CoreClient`, app entry, `NSStatusItem` menu bar, Carbon hotkey (⌃⌥), single instance, activation policy, notch `NSPanel` with `NotchShape` and spring motion, overlay cursor panel, `AppCoordinator` wiring engine events to UI and tool calls.
- [x] **P0.5 macOS tools.** Accessibility reader with `#N` elements + store, OCR fallback (Vision), ScreenCaptureKit capture/zoom, CGEvent input (click, press, type, keys, focus, set value, scroll, move), apps/windows (NSWorkspace, CGWindowList, AX), clipboard, `wait`, `cursor_point`, `draw_text`, `draw_mark`, `shell_run` with safe execution. Tool registry.
- [x] **P0.6 Voice.** Microphone capture (AVAudioEngine), speech recognition partials/finals (Speech framework), live level meter, start/stop, permissions. Optional spoken answers (AVSpeechSynthesizer) off by default. Pure policy and endpoint checks exist; a real microphone run is still manual evidence.
- [x] **P0.7 Settings, onboarding and permissions.** Native Settings window (General, Brains, Voice, Memory, Skills, Connections, Permissions, About), Keychain key storage, permission checks/deep links, onboarding flow, design tokens.
- [x] **P0.8 Scripts and CI.** `scripts/build-engine`, `scripts/dev`, `scripts/check`, `scripts/bundle`, `scripts/package`, `scripts/scenarios`, `scripts/check-bundle-config`, `scripts/check-strings`, GitHub Actions `check` workflow (macOS + Linux engine-only), docs are accurate.

## Phase 1 — Polish

- [x] **P1.1 Interactive answer cards** with markdown, copy, close, hover-pause, scroll. Layout and markdown helpers have pure checks; visual review is manual.
- [x] **P1.2 Ink drawing** progressive hand-drawn strokes, adaptive polarity, labels. Geometry and mark checks exist.
- [x] **P1.3 Notch confirmations** with keyboard focus and VoiceOver announcements. Deny/Allow buttons, Esc/Return shortcuts and accessibility labels are in `NotchView`; a VoiceOver pass is recorded separately under P3.3.
- [x] **P1.4 Typed input** window/menu command (Type to Mac) with live send. Menu command, placeholder, hints, Cancel and Send use the localization catalog.
- [x] **P1.5 History and traces** in-memory timeline, export. `TraceStore`, `TimelineStore` and `ToolTraceRecorder` checks cover consent, bounds and metadata-only exports.
- [ ] **P1.6 Multi-display and Space behaviour** verification. Coordinate and screen geometry helpers are checked (`shell.geometry.coordinates`, `shell.notch.layout`); a real multi-display and Spaces pass is not automated yet.

## Phase 2 — More capable

- [x] **P2.1 Early action** on partial transcripts (early app opens before the sentence ends). Limited to app opens by the engine session rules; other early work is not enabled.
- [x] **P2.2 Steering and barge-in** for live turns. Endpoint, steering, echo, wake and VAD checks exist; a live playback run is manual evidence.
- [ ] **P2.3 Skills and routines** recorded and replayed through the same gate. Recording, storage, Settings listing/deletion and `SkillRunner` pure checks exist; `SkillRunner` has no production invocation path through the engine gate yet. The deterministic scenario `scenario.routine.parameters-and-stop-point` covers the pure runner policy.
- [x] **P2.4 Local screen memory** opt-in, encrypted, expiring. Screen memory checks cover crypto, storage, redaction and recall; capture-boundary enforcement across every read is a later item.
- [x] **P2.5 Browser DOM bridge** extension, native host installer, relay, socket transport, snapshots and page commands. Transport and codec checks exist; page-bound identity and stale-target policy are tracked separately.
- [ ] **P2.6 More providers** (Codex CLI, Claude Code CLI, local speech models). Zig adapters and `engine/cli-routes` exist for the installed CLIs, but the Settings picker still exposes only OpenAI-compatible, Anthropic and Mock. Local speech packs can be installed and removed; executing a downloaded pack is not implemented.

## Phase 3 — Release

- [ ] **P3.1 Sparkle auto-update**, signed and notarised release, appcast. Updater code, feed parsing, policy and gates exist, and `scripts/bundle` now validates `MAC_FEED_URL` / `MAC_UPDATE_PUBLIC_KEY` and writes the update keys only for configured release bundles. Signing, notarisation, appcast publication and an upgrade rehearsal remain owner-controlled and unrecorded.
- [ ] **P3.2 Live evidence** — real-provider runs recorded in [evidence](evidence.md). The template and rules exist; every live table is intentionally empty.
- [ ] **P3.3 Accessibility pass** — VoiceOver, keyboard-only, reduce motion, multiple displays and Spaces. Labels, shortcuts and Reduce Motion branches exist in the UI; the manual pass is not recorded yet.

## Phase 4 — Quality and release readiness

- [x] **P4.1 Deterministic scenario suite.** `tests/scenarios/` and `apps/macos/Sources/MacAppTest/ScenarioChecks.swift` run the synthetic desktop fixture through pure scenario checks with an injected clock and structural metrics, without accounts, microphone, network or personal content. See [evidence](evidence.md).
- [x] **P4.2 Release update configuration.** `scripts/bundle` writes `SUFeedURL`, `SUPublicEDKey` and `SUEnableAutomaticChecks` only when both release variables are valid; `scripts/dev` and `scripts/check` clear them; `scripts/check-bundle-config` verifies accepted and rejected inputs.
- [ ] **P4.3 Localization audit.** `scripts/check-strings` reports hardcoded UI literals. The menu bar, main menu and typed input panel now use the eight-language catalog. The report still lists literals in `MacKit/Overlay/AnswerCard.swift` and `MacKit/Settings/VoiceSettingsPane.swift`, pending their owners.
- [x] **P4.4 Extension setup path.** [setup](setup.md) and the Connections pane document loading the unpacked extension and installing the native host; a live browser run is manual evidence.
