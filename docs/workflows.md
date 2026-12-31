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

Never commit keys, certificates or feed secrets. Signing, notarisation and update keys stay in GitHub Secrets and are passed to scripts through the environment.
