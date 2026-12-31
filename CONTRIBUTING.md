# Contributing to Mac

Thanks for wanting to make Mac better. It is a small codebase with a strict separation of concerns, and PRs that keep that line clean are welcome.

## Setup

```sh
git clone https://github.com/aaravbangsmetal/mac.git
cd mac
scripts/check
scripts/dev
```

You need macOS 26+, Xcode 26+ and Zig 0.17.1.

## Ground rules

1. Read [AGENTS.md](AGENTS.md) and the docs it lists.
2. One task, one branch, one PR. Keep unrelated changes out.
3. Run `scripts/check` before handing work off. If a check fails, say so in the PR.
4. Update docs in the same PR as the behaviour they describe.
5. Never copy code, assets, text or distinctive UI from another product. Write everything fresh and say so in the PR.
6. Add tests: Zig `test` blocks for engine logic; `mac-app-test` checks for Swift logic.
7. Never log screen content, speech, typed text, model replies or keys.

## Names

- `engine: ...`, `app: ...`, `docs: ...`, `fix: ...`, `feat: ...`, `test: ...`.
- PR titles are imperative and scoped: `feat(engine): stream provider responses`.
- Commit bodies explain what changed and what was verified.

## Agent and model

Every PR must say which agent and model produced it in the `## Agent` section of the template.

## Review

Maintainers review and merge. Squash merges only; branches are kept.
