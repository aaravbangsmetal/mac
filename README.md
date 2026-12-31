# Mac

[![check](https://github.com/aaravbangsmetal/mac/actions/workflows/check.yml/badge.svg?branch=main)](https://github.com/aaravbangsmetal/mac/actions/workflows/check.yml)
[![license](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**The open-source Jarvis for macOS.** A native computer-use agent that lives in your notch, listens while you speak, and gets things done on your Mac.

Mac is a two-part system:

- **`engine/`** — a small, fast static library written in **Zig**. It owns the agent loop: prompting, providers, tool catalog, safety gate, conversation state and verification. It never touches the screen, the microphone or the UI.
- **`apps/macos/`** — a native **Swift 6 / SwiftUI + AppKit** app. It owns the notch, overlay cursor, accessibility tools, screen capture, speech, permissions, settings and onboarding. It never calls a model.

The two halves talk over one narrow C ABI (`include/mac_core.h`) using newline-delimited JSON messages (`docs/protocol.md`).

## Why it exists

Other assistants make you choose between private and capable. Mac is built for developers who want a fast, local-first agent they can read, fork and make their own:

- **Native macOS, no web shell.** SwiftUI and AppKit surfaces, real system materials, Apple-style spring motion, a cursor you can see, and a notch that behaves like the Dynamic Island.
- **Bring your own brain.** OpenAI-compatible endpoints (OpenAI, OpenRouter, Groq, local Ollama / LM Studio), Anthropic, and a deterministic built-in mock route for tests.
- **Your keys stay yours.** Keys live in the macOS Keychain (or engine memory while running). Mac never logs what is on your screen, what you say, or what a model replies.
- **Safe by construction.** Models can only request tool calls. A local, deterministic gate decides what runs, and the asking-first list cannot be weakened by settings or prompts.
- **One process.** No Electron, no helper daemon, no Python runtime.

## Requirements

- macOS 26 or later on Apple silicon
- Xcode 26 or later (Swift 6)
- [Zig 0.17.1](https://ziglang.org/download/)

## Build and run

```sh
scripts/build-engine      # builds engine/zig-out/lib/libmaccore.a
scripts/dev               # builds + bundles dist/Mac Dev.app and launches it
scripts/check             # everything CI runs
scripts/scenarios         # deterministic synthetic-desktop scenario summary
```

## Using Mac

1. Launch **Mac Dev**. Full first-run steps are in [docs/setup.md](docs/setup.md).
2. Open **Settings › Brains** and configure a provider (for example OpenAI-compatible with a key and model, or Mock to try the UI without an account).
3. Press **⌃⌥** (or **Mac › Start Session**) and speak, or choose **Type to Mac…** from the status item menu and type.
4. Optional: open **Settings › Connections** to load the unpacked browser extension and install its native host. See [docs/setup.md](docs/setup.md#browser-extension-optional).

Mac never speaks unless you turn on **Speak answers**. The notch shows state, the current step and short results. Release bundles can carry a signed update feed when maintainers configure it; development builds never include release update credentials ([updates](docs/updates.md), [release](docs/release.md)).

## Repository map

| Path | What it is |
|---|---|
| `engine/` | Zig static library, C ABI, tests |
| `include/mac_core.h` | The only interface between engine and app |
| `apps/macos/` | Native Swift app package (`MacKit`, `MacApp`, `MacAppTest`) |
| `tests/scenarios/` | Synthetic desktop fixture and deterministic scenario notes |
| `docs/` | Architecture, behaviour, setup, design, protocol, phases, evidence, decisions |
| `scripts/` | `build-engine`, `dev`, `check`, `scenarios`, `bundle`, `package`, `check-bundle-config`, `check-strings` |

## Contributing

New contributors are very welcome.

1. Read [AGENTS.md](AGENTS.md) — the rules that keep the engine and app clean.
2. Read [CONTRIBUTING.md](CONTRIBUTING.md) — setup, repo tour, tests, how to pick a task and open a PR.
3. Look at [docs/phases.md](docs/phases.md) or issues labelled **good first issue** / **help wanted**.
4. Run `scripts/check`, then open a PR using the template.

Security issues go through [SECURITY.md](SECURITY.md), not public issues. Everyone participating follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## Project links

- [Architecture](docs/architecture.md) · [Protocol](docs/protocol.md) · [Behaviour](docs/behaviour.md)
- [Setup](docs/setup.md) · [Design](docs/design.md) · [Native macOS guide](docs/native-macos.md) · [Brains](docs/brains.md)
- [Phases](docs/phases.md) · [Evidence](docs/evidence.md) · [Decisions](docs/decisions.md)
- [Release](docs/release.md) · [Updates](docs/updates.md) · [Localization](docs/localization.md)

## License

MIT — see [LICENSE](LICENSE).
