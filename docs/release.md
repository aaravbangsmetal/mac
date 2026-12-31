# Release

Releases are cut from `main` by a maintainer. Signing, notarisation and the
update feed are owner-controlled; the repository carries the packaging and
validation path, not the credentials.

## Local candidate

```sh
scripts/check
scripts/package 0.1.0 1
```

That creates `dist/Mac.app`, `dist/Mac-0.1.0.zip` and its SHA-256. By default
the bundle is ad-hoc signed. Set `MAC_SIGN_IDENTITY` to a Developer ID
Application identity to sign with hardened runtime and a secure timestamp.

`scripts/check` includes the deterministic scenario suite (through
`mac-app-test`), checks the localization report, bundles the development app
without update keys, checks that bundle with `scripts/check-bundle-config`,
and verifies the signature.

## Update configuration

`scripts/bundle` accepts two optional environment variables, **both or
neither**:

| Variable | Value | Validation |
|---|---|---|
| `MAC_FEED_URL` | HTTPS URL of the published appcast | absolute `https://` URL, non-empty host, no user information, no whitespace, host must not end in `.invalid` |
| `MAC_UPDATE_PUBLIC_KEY` | Base64 EdDSA public key from Sparkle's `generate_keys` | canonical Base64 that decodes to exactly 32 bytes |

When both are valid, the release bundle's `Info.plist` receives:

- `SUFeedURL` with the escaped feed URL;
- `SUPublicEDKey` with the public key;
- `SUEnableAutomaticChecks` = `true`.

When both are unset, none of those keys is written and the updater stays off.
When only one is set, or either value is invalid, `scripts/bundle` exits
non-zero before touching the output bundle. `scripts/package` passes the
environment through to `scripts/bundle`.

Development bundles never carry release credentials:

- `scripts/dev` clears `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` before
  calling `scripts/bundle`;
- `scripts/check` clears them before building `dist/Mac Dev.app`;
- `scripts/check-bundle-config` proves unset variables omit the keys, valid
  variables write all three, and invalid combinations fail — using a dummy
  bundle with no real credentials.

The release and package-dry-run workflows pass the non-secret repository
variables `MAC_FEED_URL` and `MAC_UPDATE_PUBLIC_KEY` to `scripts/package`.
Configure them in the repository settings before publishing a feed; until
then they are empty and release bundles omit the update keys. The feed URL
and public key are public values, never secrets. The update private key stays
in an encrypted secret for appcast signing, never in the repository.

See [updates](updates.md) for the app-side updater, feed format and release
flow.

## Tag and publish

1. Update `CHANGELOG.md` and the dev version in `scripts/dev` if needed.
   Supply a three-part version such as `0.1.0` and an integer build number
   when packaging.
2. Tag and push:
   ```sh
   git tag -a v0.1.0 -m "Mac 0.1.0"
   git push origin v0.1.0
   ```
3. The **release** workflow runs `scripts/check`, packages `Mac-0.1.0.zip`,
   and creates a **draft** GitHub release with the zip and checksum attached.
4. Review the draft: title, notes (copy the matching `CHANGELOG.md` section),
   assets, and check the packaged `Info.plist` update keys when update
   variables are configured.
5. Publish the release. Add the `MAC_SIGN_IDENTITY` secret before cutting a
   public build; without it the zip is ad-hoc signed and Gatekeeper warns
   users.

## Verification and pending owner setup

The following are separate from the automated bundle checks and are not yet
recorded for a real release:

- Developer ID signing and notarisation of the app bundle, including nested
  `Sparkle.framework` and helper executables (`codesign --verify --deep
  --strict` and Gatekeeper assessment on a clean Mac);
- publishing an appcast and archive at the HTTPS feed URL, with the EdDSA
  signature checked against `SUPublicEDKey`;
- an upgrade rehearsal from the previous signed build to the signed candidate,
  plus rejection of a tampered or malformed update;
- recording the measured results in [evidence](evidence.md).

## Checklist

- [ ] `scripts/check` green on the tagged commit
- [ ] `CHANGELOG.md` updated
- [ ] Draft release assets and checksum verified
- [ ] Signed and notarised build when owner signing credentials are configured
- [ ] Release `Info.plist` carries the intended `SUFeedURL`, `SUPublicEDKey`
      and `SUEnableAutomaticChecks` (or omits them intentionally)
- [ ] `docs/evidence.md` updated with real-provider and upgrade-rehearsal runs
      for this build
