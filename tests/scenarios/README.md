# Deterministic scenario suite

This directory holds the synthetic fixtures for the scenario checks registered
in `apps/macos/Sources/MacAppTest/ScenarioChecks.swift`. The checks use no
account, microphone, network, Keychain entry, Accessibility grant or personal
desktop content.

- `fixtures/synthetic-desktop.json` describes a disposable two-window editor:
  two drafts, a delayed progress control, a scrolling list, a changing status
  label, one excluded app and a synthetic browser page. `ScenarioHarness.swift`
  loads it with `JSONDecoder`.
- `ScenarioChecks.swift` mirrors the acceptance scenarios from
  `docs/evidence.md`: corrections, cursor-only pointing, waits, local draft
  verification, stop paths, stale browser targets, failed-write claims,
  disconnect reconciliation, offline speech, routine replay, continuation and
  capture boundaries.
- Every scenario runs against a deterministic `ScenarioClock`, records
  structural counts and phase durations in `ScenarioMetrics`, and registers a
  `scenario.…` check in `mac-app-test`.

Run them with `scripts/scenarios` (or `scripts/check`, which runs the same
`mac-app-test` suite). The scenario harness tests pure policy mirrors and the
existing pure MacKit helpers. Live providers, audio, permissions, real
windows and Sparkle installation are verified separately and recorded in
`docs/evidence.md` only when measured on real hardware.
