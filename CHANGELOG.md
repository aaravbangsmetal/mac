# Changelog

All notable changes to Mac are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Zig engine (`engine/`) with C ABI, JSON line protocol, session state machine, tool catalog, safety gate, prompt and providers.
- Native Swift/AppKit/SwiftUI macOS app (`apps/macos/`) with notch, overlay cursor, tools, voice, settings, onboarding and permissions.
- Build and check scripts, GitHub Actions CI and docs.
- Deterministic synthetic-desktop scenario suite (`scenario.…` checks, `tests/scenarios/fixtures/synthetic-desktop.json`, `scripts/scenarios`) covering corrections, pointing, waits, draft verification, stop paths, stale browser approvals, failed-write claims, provider disconnect, offline speech, routine replay, continuation and capture boundaries without accounts, microphone, network or personal content.
- Scenario metrics summary with deterministic phase durations, request counts, duplicate-effect counts and stop-to-last-input latency; `docs/evidence.md` measurement template (live measurements pending, never fabricated).
- Release update configuration validation in `scripts/bundle` (`MAC_FEED_URL`, `MAC_UPDATE_PUBLIC_KEY`), verified by `scripts/check-bundle-config`; development bundles clear release update variables.
- Localization audit script `scripts/check-strings`, localized status menu, main menu edit commands and typed input panel keys in all eight languages; `docs/setup.md` with the browser extension setup path.

### Changed

- Updated `docs/phases.md`, `docs/design.md`, `docs/release.md`, `docs/updates.md`, `README.md`, `AGENTS.md` and `CONTRIBUTING.md` to match implemented paths and commands. Release and package-dry-run workflows pass non-secret `MAC_FEED_URL` / `MAC_UPDATE_PUBLIC_KEY` repository variables through to packaging; CI prints the scenario summary.
