# Evidence

Measurements for Mac live here. This file is a record, not a target: every row
must come from a real run of a named build on named hardware. Estimates,
budgets and hopes belong in issues or design notes, not in these tables.

## Rules

- Record only measurements that were taken. Never fill a row from a test-clock
  scenario, a review estimate or a different machine.
- State the bundle build or commit, hardware model, macOS version, route or
  provider, and the sample count before quoting a median or 95th percentile.
- Set no speed target until a baseline has at least one recorded sample set on
  the hardware class it matters for.
- Store structural fields only: scenario name, route id, counts, durations and
  stable result codes. Never record screen text, speech, typed content, model
  replies, feed URLs, request URLs or keys.
- The deterministic scenario suite verifies behaviour and instrumentation. Its
  durations use an injected test clock and are not latency measurements.

## Verification status

| Area | Automated today | Live verification |
|---|---|---|
| Deterministic acceptance scenarios | `scripts/scenarios` / `scripts/check` run the `scenario.…` checks in `mac-app-test` against `tests/scenarios/fixtures/synthetic-desktop.json` | Not applicable: pure logic, synthetic clock |
| Bundle update configuration | `scripts/check-bundle-config` checks accepted and rejected `MAC_FEED_URL` / `MAC_UPDATE_PUBLIC_KEY` values with a dummy bundle | Signed, notarised update delivery and upgrade rehearsal: not yet recorded |
| Localization catalog | `l10n.…` checks in `mac-app-test` cover key parity, placeholders and formatting across all eight languages | Native-speaker review: not yet recorded |
| Real providers | Request-building and parser checks exist | No live-provider measurements recorded |
| Microphone and speech | Pure policy, endpoint and audio-math checks exist | No microphone or recognizer measurements recorded |
| Permissions and recovery | Permission state checks exist | Manual permission-recovery run: not yet recorded |
| Accessibility and multi-display | Layout and geometry helpers are checked | VoiceOver, keyboard-only, Reduce Motion, multiple displays and Spaces: not yet recorded |

## Deterministic scenario evidence

The scenario table describes what the `scenario.…` checks assert. It is not a
latency or success-rate measurement. `scripts/scenarios` prints one summary row
per scenario from the deterministic harness clock and fails if any scenario
check fails.

| Scenario check | Acceptance request or event | Structural evidence asserted |
|---|---|---|
| `scenario.fixture.synthetic-desktop` | Disposable fixture | Two drafts, delayed control transitions at synthetic times, cycling label, scrolling list, excluded app and browser page all decode |
| `scenario.target.correction-supersedes` | Open editor, then “actually the other window” | One resolved final target, superseded queued steps, one launch/focus/write on the corrected window, no send |
| `scenario.pointing.cursor-only` | Point out a control | Cursor move and mark only; zero activation, focus, launch, write or send effects |
| `scenario.wait.state-and-timeout` | Wait for import to finish | Delayed state recognised once; unrelated motion leaves polls and deadline unchanged; timeout is explicit; cancellation returns without polling |
| `scenario.draft.verified-no-send` | Write this as a draft | Intended draft verified locally, other draft unchanged, unfocused target refused, zero send effects |
| `scenario.stop.releases-and-blocks` | Stop during drag, playback, approval or stalled provider | Held input released, playback stopped, approval rejected, queued actions cancelled, late result ignored, zero effects after stop |
| `scenario.browser.navigation-invalidates-approval` | Page navigates after approval | Old approval becomes stale, no command dispatched, fresh snapshot required, reload invalidates again |
| `scenario.verification.claim-after-failed-write` | Model says done after a failed write | Unchanged field is contradicted and reported unverified, never completed; observed change verified; informational reply needs no evidence |
| `scenario.provider.disconnect-reconciles` | Provider disconnects after dispatch | Effect observed once, zero retries, no fallback or context disclosure without consent; unobserved write stays uncertain and is not replayed |
| `scenario.speech.offline-unavailable-explicit` | Offline speech with Apple recognition unavailable | Local pack selected when installed; explicit unavailable otherwise; no network engine selected |
| `scenario.routine.parameters-and-stop-point` | Run a saved routine | Missing parameters run zero steps, verification failure stops before later steps, parameters substitute deterministically, fresh consent is requested on replay and denial stops |
| `scenario.continuation.opt-in-context` | Continue yesterday’s task | Only opted-in current-app context included, completed steps skipped, fresh observation required, no replay of completed steps |
| `scenario.capture.excluded-app-no-data` | Excluded app in foreground | Every capture surface denied with no delivered payload; non-foreground target denied; foreground non-excluded app allowed |

## Live measurement template

Copy a section for each measured build. Leave the placeholder rows until a run
actually happens; do not delete the headings.

### Build and hardware

| Field | Value |
|---|---|
| Date (UTC) | not recorded |
| Commit or bundle build | not recorded |
| Hardware model and chip | not recorded |
| Memory | not recorded |
| macOS version | not recorded |
| Build type | not recorded |
| Route or provider profile | not recorded |

### End-to-end latency

| Scenario | Path | Samples | Median (ms) | p95 (ms) | Notes |
|---|---|---|---|---|---|
| Speech end to first useful action | cold / warm | 0 | not measured | not measured | |
| Action dispatched to verified result | cold / warm | 0 | not measured | not measured | |
| Stop to last dispatched input | cold / warm | 0 | not measured | not measured | |

### Counts and safety

| Scenario | Provider requests | Duplicate effects | Unintended submissions | Actions after stop | Task success |
|---|---|---|---|---|---|
| Deterministic acceptance suite | harness only | 0 (asserted) | 0 (asserted) | 0 (asserted) | pass/fail per check |
| Live run | not measured | not measured | not measured | not measured | not measured |

### Peak memory

Peak memory is not available from the pure Swift harness. Record it from a
release build of the bundled app on named hardware using a system memory tool,
and note the tool and sampling interval.

| Scenario | Path | Samples | Peak resident memory | Tool and interval | Notes |
|---|---|---|---|---|---|
| Idle after launch | cold / warm | 0 | not measured | not recorded | |
| Voice turn with screen read | cold / warm | 0 | not measured | not recorded | |
| Long turn with browser actions | cold / warm | 0 | not measured | not recorded | |

## Release rehearsal template

| Check | Build | Result | Notes |
|---|---|---|---|
| Previous signed build offers the signed candidate | not recorded | not recorded | |
| Invalid signature or malformed feed rejected | not recorded | not recorded | |
| Notarised bundle passes Gatekeeper | not recorded | not recorded | |
| Update configuration present only in release bundle | not recorded | not recorded | `scripts/check-bundle-config` covers the dummy-bundle rule; real release bundle not recorded |

## Current gaps

- No live-provider, microphone, permission, accessibility or update-delivery
  measurements have been recorded yet.
- `docs/evidence.md` was introduced with the quality harness; all live tables
  are empty on purpose.
- The deterministic scenario harness mirrors pure policy and uses existing pure
  MacKit helpers. It does not exercise real windows, providers, audio hardware
  or Sparkle installation.
- Peak memory requires a live process measurement; the harness reports it as
  `unavailable`.
