# Release

Releases are cut from `main` by a maintainer.

## Local candidate

```sh
scripts/check
scripts/package 0.1.0 1
```

That creates `dist/Mac.app`, `dist/Mac-0.1.0.zip` and its SHA-256. By default the bundle is ad-hoc signed. Set `MAC_SIGN_IDENTITY` to a Developer ID Application identity to sign with hardened runtime and a secure timestamp.

## Tag and publish

1. Update `CHANGELOG.md` and the dev version in `scripts/dev` if needed. Supply a three-part version such as `0.1.0` and an integer build number when packaging.
2. Tag and push:
   ```sh
   git tag -a v0.1.0 -m "Mac 0.1.0"
   git push origin v0.1.0
   ```
3. The **release** workflow runs `scripts/check`, packages `Mac-0.1.0.zip`, and creates a **draft** GitHub release with the zip and checksum attached.
4. Review the draft: title, notes (copy the matching `CHANGELOG.md` section), assets.
5. Publish the release. Add the `MAC_SIGN_IDENTITY` secret (and notarisation credentials) before cutting a public build; without them the zip is ad-hoc signed and Gatekeeper warns users.

## Checklist

- [ ] `scripts/check` green on the tagged commit
- [ ] `CHANGELOG.md` updated
- [ ] Draft release assets and checksum verified
- [ ] Signed/notarised build when a Developer ID is configured
- [ ] `docs/evidence.md` updated with real-provider runs for this build
