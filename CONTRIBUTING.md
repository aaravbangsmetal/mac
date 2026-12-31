# Contributing to Mac

Mac is built in the open. Whether you fix a typo, add a provider, or make the notch feel better, you're welcome here.

## Ground rules

- Be kind. Read the [Code of Conduct](CODE_OF_CONDUCT.md).
- Security reports go privately — see [SECURITY.md](SECURITY.md), not a public issue.
- Read [AGENTS.md](AGENTS.md) before changing code. It has the rules the project is built on.
- **Write original code.** Never copy code, assets, text or distinctive UI from another product.
- **Never log content.** Screen text, speech, typed text, model replies and keys never appear in logs.
- Fixes and features come with tests. Docs change in the same PR as the behaviour they describe.

## Setup

Requirements: macOS 26 or later (Apple silicon), Xcode 26 or later, [Zig 0.17.1](https://ziglang.org/download/).

```sh
git clone https://github.com/aaravbangsmetal/mac.git
cd mac
scripts/check    # format, build, tests, bundle — run this before every PR
scripts/dev      # build and launch dist/Mac Dev.app
```

Other useful commands:

| Command | What it does |
|---|---|
| `scripts/build-engine` | Builds `engine/zig-out/lib/libmaccore.a` (add `-Doptimize=ReleaseSafe` for release) |
| `zig build test` (in `engine/`) | Engine tests only |
| `swift run --package-path apps/macos mac-app-test` | App checks only, including the deterministic `scenario.…` suite |
| `scripts/scenarios` | Runs `mac-app-test` and prints the scenario summary table |
| `scripts/check-strings` | Reports hardcoded UI literals outside the localization catalog (add `--strict` to fail) |
| `scripts/check-bundle-config` | Verifies `scripts/bundle` update configuration rules with a dummy bundle |
| `swift build --package-path apps/macos` | Build the Swift package |
| `scripts/check --engine-only` | Header sync + Zig format/build/tests (no Mac app) |
| `scripts/package 0.1.0 1` | Release bundle + zip in `dist/` (passes `MAC_FEED_URL` / `MAC_UPDATE_PUBLIC_KEY` when set) |

## Repository tour

| Path | What is there |
|---|---|
| `engine/src/abi.zig` | C ABI exports, inbox/outbox queues, worker thread |
| `engine/src/session.zig` | Turn state machine, cancellation, tool round trips |
| `engine/src/gate.zig` | Deterministic allow / ask / deny safety gate |
| `engine/src/catalog.zig` | Tool definitions and schemas sent to providers |
| `engine/src/prompt.zig` | System prompt |
| `engine/src/providers/` | OpenAI-compatible SSE, Anthropic, mock route, HTTP |
| `include/mac_core.h` | The only interface between engine and app |
| `apps/macos/Sources/MacKit/CoreBridge/` | C ABI wrapper and event reader |
| `apps/macos/Sources/MacKit/Session/` | AppCoordinator and turn state reducer |
| `apps/macos/Sources/MacKit/Notch/` | Notch panel, shape and SwiftUI view |
| `apps/macos/Sources/MacKit/Overlay/` | Cursor, cards and drawing overlay |
| `apps/macos/Sources/MacKit/Tools/` | Accessibility, input, ScreenCaptureKit, OCR, windows, clipboard, shell |
| `apps/macos/Sources/MacKit/Voice/` | Microphone capture and speech recognition |
| `apps/macos/Sources/MacKit/Settings/` | Settings store, Keychain, Settings window and panes, permissions |
| `apps/macos/Sources/MacKit/Onboarding/` | First-run onboarding |
| `apps/macos/Sources/MacApp/` | `@main`, app delegate, menu bar, hotkey, typed input |
| `apps/macos/Sources/MacAppTest/` | `mac-app-test` checks (`check("name") { ... }`), including `ScenarioChecks.swift` and pure scenario harness |
| `tests/scenarios/` | Synthetic desktop fixture and deterministic scenario suite notes |
| `docs/` | Architecture, protocol, behaviour, setup, design, phases, evidence, decisions |

Before touching UI, read [docs/design.md](docs/design.md) and [docs/native-macos.md](docs/native-macos.md). Before touching the engine/app boundary, read [docs/protocol.md](docs/protocol.md).

## Finding something to work on

1. Look at [docs/phases.md](docs/phases.md). Unchecked items are the roadmap; each is meant to be one PR.
2. Browse issues labelled **good first issue** or **help wanted**.
3. Have an idea? Open an issue describing the problem first, or a draft PR if it is small.

Comment on the issue you want to take so nobody duplicates work, then open a draft PR early. It is fine to ask questions in the draft.

## How to change things

**One task, one branch, one PR.**

1. Branch from `main`:
   ```sh
   git switch -c feat/notch-confirm-buttons
   ```
   Prefixes: `feat/`, `fix/`, `docs/`, `test/`, `refactor/`, `chore/`.
2. Make the change in the paths your task owns. Don't reformat untouched code.
3. Add or update tests:
   - **Zig:** `test "..." { ... }` blocks next to the code they cover. Use fixed inputs; no network or filesystem side effects.
   - **Swift:** add checks in `apps/macos/Sources/MacAppTest/` with `check("area.what-it-does") { ... }` and `expect`/`expectEqual`. They must not require Accessibility, Screen Recording, speech or microphone permissions, or a real Keychain entry — factor pure helpers and inject fakes.
4. Run `scripts/check` and fix everything it reports.
5. Commit with a clear message:
   ```
   fix(engine): stop repeating the same tool call in one turn

   Reject an identical name + arguments call twice in a row and tell the
   model what happened, instead of looping until the turn budget runs out.
   ```
6. Push and open a pull request. Fill in the template: **Summary**, **Related issue**, **Agent** (agent and model used) and **Testing** (exact commands and results). Say what you did not run.
7. Keep the PR focused. Reviewers may ask for a follow-up PR instead of expanding it.

### Changing the engine/app boundary

`include/mac_core.h` and the messages in `docs/protocol.md` are a contract. If a task needs a new message, field or tool, land that contract change in a **separate PR first** (header + protocol doc + engine and app accepting it), then build the feature on top.

`include/mac_core.h` and `apps/macos/Sources/CMacCore/include/mac_core.h` must stay identical; `scripts/check` verifies this.

### Adding a tool

1. Add the entry to `docs/protocol.md` (arguments and result shape).
2. Add its definition to `engine/src/catalog.zig` and the gate rule in `engine/src/gate.zig` (allow, ask or deny).
3. Implement the execution in `apps/macos/Sources/MacKit/Tools/ToolRegistry.swift`.
4. Add engine tests for the gate/catalog and a Swift check for the pure logic.

Tools that send, delete, buy, pay or touch credentials must be **ask** or **deny** in the gate — see [docs/behaviour.md#asking-first](docs/behaviour.md#asking-first).

### Adding a provider

Add `engine/src/providers/<name>.zig` with request building and SSE parsing as pure functions, a `provider` id in `connect`/config, and unit tests with recorded chunk strings. No live network in tests. Document the route in [docs/brains.md](docs/brains.md).

## Style

- **Zig:** `zig fmt`; explicit allocators; no panics on I/O, network or parsed data; errors carry a protocol code; comments explain why.
- **Swift:** Swift 6 language mode; UI on `@MainActor`; no blocking work on the main thread; no force unwraps of external data; files named after their main type; semantic system colors/materials only.
- **Docs:** plain, short sentences. No external product names or borrowed text.
- **Commits/PRs:** imperative, scoped (`feat(engine): …`, `fix(app): …`, `docs: …`). Explain what changed and what you verified.

## Review and merge

- Maintainers review. Address comments or resolve them with a reason.
- CI (`engine` on Linux, `check` on macOS) must be green before merge.
- Maintainers squash-merge. Branches are kept.
- Reviewers do not merge someone else's PR without the author's request.

## Release

See [docs/release.md](docs/release.md). Releases are cut by maintainers from `main` with a version tag.

## Questions

Open a GitHub issue with the **question** label or start a discussion. If something in these docs is wrong or confusing, a PR fixing it is very welcome.

## License

By contributing you agree your contribution is licensed under the [MIT License](LICENSE), the same license as the rest of the project.
