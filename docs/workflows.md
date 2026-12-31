# Workflows

All automation lives in `.github/workflows/` and uses only the repository token.

| Workflow | Trigger | What it does |
|---|---|---|
| `check` | PR, push to `main` | Engine-only checks on Ubuntu (`scripts/check --engine-only`) and the full build/tests/bundle on macOS 26 (`scripts/check`). |
| `PR labels` | PR opened/updated | Applies area labels from `.github/labeler.yml`. |
| `pr-hygiene` | PR opened/edited | Comments when the PR title or description misses the conventions; removes the comment once fixed. |
| `welcome` | First issue or PR | Friendly first-time contributor comment. |
| `release` | Tag `v*` or manual | Runs checks, packages `Mac-<version>.zip` + SHA-256, creates a **draft** GitHub release. |
| `package (dry run)` | Manual | Runs checks and packages a zip; uploads it as a workflow artifact without publishing. |
| `nightly` | Daily 03:00 UTC, manual | Runs the full `scripts/check` on macOS 26. |
| `CodeQL` | PR/push `main`, weekly | CodeQL analysis for GitHub Actions workflows. |
| `workflow lint` | Changes to `.github/workflows` or `scripts` | Validates workflow YAML. |
| `stale` | Daily 05:00 UTC | Marks inactive issues (90 days) and PRs (45 days) stale, closes after 14 more days. Exempts `pinned`, `security`, `good first issue`, `help wanted`. |
| `label sync` | Changes to `.github/labels.yml`, manual | Keeps repository labels in sync with `.github/labels.yml`. |

## Secrets

| Secret | Used by | Purpose |
|---|---|---|
| `MAC_SIGN_IDENTITY` | `release`, `package (dry run)` | Optional Developer ID Application identity for signing. Without it bundles are ad-hoc signed. |

Repository **variables** (not secrets) configure the update feed when set:

| Variable | Used by | Purpose |
|---|---|---|
| `MAC_FEED_URL` | `release`, `package (dry run)` | HTTPS appcast URL written to the packaged bundle's `SUFeedURL`. |
| `MAC_UPDATE_PUBLIC_KEY` | `release`, `package (dry run)` | Base64 EdDSA public key written to `SUPublicEDKey`. |

Both must be set together and valid, or neither is written. Development bundles never include them.

`scripts/check` also runs `scripts/check-strings` (report of hardcoded UI literals), `scripts/check-bundle-config` (dummy-bundle verification of update keys) and the full `mac-app-test` suite including the deterministic scenario checks. `scripts/scenarios` runs the suite and prints the scenario summary table.

Never commit keys, certificates or feed secrets. Signing, notarisation and update keys stay in GitHub Secrets and are passed to scripts through the environment.
