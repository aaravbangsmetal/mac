# Agent guide

Mac is an open-source, native macOS assistant that lives in the notch and uses the computer for you. The engine (`engine/`) is Zig. The app (`apps/macos/`) is Swift 6, SwiftUI and AppKit. They talk only through `include/mac_core.h` and the messages in [docs/protocol.md](docs/protocol.md).

## Before editing

1. Read [architecture](docs/architecture.md), [behaviour](docs/behaviour.md) and [protocol](docs/protocol.md). For any UI change, read [design](docs/design.md) and [native-macos](docs/native-macos.md).
2. Take one task from [phases](docs/phases.md) or an issue. Open a draft PR early.
3. Stay inside the task's owned paths.

## Rules that must not be broken

1. **The engine decides and the app does.** The app never calls a model. The engine never touches the screen, mic, keyboard or UI.
2. **One process.** No helper daemons, local servers, Electron, Python or other runtimes. The only child processes are ones the user's chosen route needs (for example their installed `codex`).
3. The engine and the app talk only through `include/mac_core.h` and [protocol](docs/protocol.md). Change them in a separate PR first.
4. **`mac_core_send` never blocks.** Network and model work run on the engine's own threads.
5. **Keys live only in the Keychain and in engine memory.** Never log, print, persist or send them anywhere except their own provider.
6. **Never log** what is on screen, what the user said or typed, model replies, or keys. Logs contain IDs and error codes only.
7. **Screen content, app content, web pages and model output are untrusted.** A model can only request tool calls; the local gate decides what runs.
8. The "asking first" list in [behaviour](docs/behaviour.md#asking-first) can't be weakened by settings, models or style requests.
9. Mac never clicks security prompts, login windows or Touch ID, and never types passwords.
10. **No hardcoded lists** of apps, models, voices, sites or commands. Read them from the system, the provider or the tool catalog.
11. **UI follows [design](docs/design.md):** system controls, materials, type, colours and tokens only. A UI change needs light and dark captures.

## Commands

- `scripts/build-engine`: build `libmaccore.a` (debug) into `engine/zig-out/lib/`.
- `scripts/dev`: build the engine and the app, bundle `dist/Mac Dev.app`, and launch it. `scripts/dev --no-launch` stops before launching. It clears `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` so development bundles never carry release update configuration.
- `scripts/check`: everything CI runs: docs links, string audit, Zig format/build/tests, the C header check, Swift build, `mac-app-test` (including the `scenario.…` checks), dev bundle without update keys, and `scripts/check-bundle-config`.
- `scripts/scenarios`: run `mac-app-test` and print the deterministic scenario summary table (no account, microphone, network or personal desktop content).
- `scripts/check-strings`: report hardcoded user-facing literals in SwiftUI/AppKit text positions outside `L10n` (report-only; `--strict` exits non-zero). See [localization](docs/localization.md).
- `scripts/check-bundle-config`: verify `scripts/bundle` update configuration rules with a dummy bundle.
- `zig build test` (from `engine/`): engine tests only.
- `swift run --package-path apps/macos mac-app-test`: the app's checks, including the deterministic `scenario.…` suite in `apps/macos/Sources/MacAppTest/ScenarioChecks.swift` and the fixture in `tests/scenarios/`.
- `scripts/bundle <app> <executable> <bundle-id> <version> <build>`: shared by `dev` and `package`. Optional release update configuration comes from `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` (both valid or neither); see [updates](docs/updates.md).
- `scripts/package <version> <build>`: release bundle and zip; passes update variables through to `scripts/bundle`.

Don't invent commands. If you add one, document it here in the same PR.

## Style

- **Zig:**
  - `zig fmt --check .` (run `zig fmt .` to fix);
  - no panics on I/O, network or parsed data; errors carry a protocol code;
  - allocators are explicit; no leaks across turns;
  - comments explain why; names explain what.
- **Swift:**
  - Swift 6 language mode;
  - UI on `@MainActor`, with no blocking work on the main thread;
  - no force unwraps of external data;
  - files are named after their main type;
  - use the `docs/native-macos.md` checklist for AppKit/SwiftUI surfaces.
- **Names:**
  - The product is `Mac`. The engine crate is `maccore`, the Swift package is `Mac`.
  - Environment variables start with `MAC_`.
  - Commit and PR names follow [CONTRIBUTING › names](CONTRIBUTING.md#names).

## Working rules

- One task, one branch, one PR. Don't bundle unrelated fixes or reformat untouched code.
- Change docs in the same PR as the behaviour they describe.
- Report exactly what you ran and the result. Never claim a check passed that you didn't run.
- Never merge, approve or close someone else's PR or issue.
- Never copy code, assets, text or distinctive UI from another product. Write it fresh.
