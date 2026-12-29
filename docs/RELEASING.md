# Releasing

Releases are disk images on GitHub Releases. Installed copies update themselves with [Sparkle](https://sparkle-project.org), which reads `appcast.xml` from the latest release.

## Making a release

1. Set `MARKETING_VERSION` in `apple/project.yml` (always `x.y.z`, always higher).
2. If a dependency changed, run `scripts/notices.sh`.
3. Commit, and push a matching tag: `git tag v0.2.0 && git push origin v0.2.0`.
4. The Release workflow runs the checks, builds the app and drafts a release. Try the disk image and edit the notes.
5. Publish the draft. That's when installed copies are offered the update. A release marked as a pre-release isn't offered to anyone.

`scripts/release.sh` builds the same files locally, in `target/release-artifacts/`.

## The update key

Installed copies only accept updates signed with the private half of `SUPublicEDKey` (in `apple/Solitude/Info.plist`). It's in the login keychain of the Mac that made it, under the account `au.conr.solitude`. **If it's lost, installed copies may never be able to update themselves again**, so keep a copy in a password manager.

Sparkle's `generate_keys` is in `target/xcode-dist/SourcePackages/artifacts/sparkle/Sparkle/bin/` once `scripts/release.sh` has run. To export the key and give it to the workflow:

```sh
generate_keys --account au.conr.solitude -x key.txt
gh secret set SPARKLE_PRIVATE_KEY <key.txt     # then save it in a password manager
rm key.txt
```

## Developer ID signing

Until the app is signed with a Developer ID, macOS blocks it the first time it's opened. The user has to choose System Settings → Privacy & Security → Open Anyway.

After joining the Apple Developer Program, create a *Developer ID Application* certificate and an App Store Connect API key, and add these repository secrets. The workflow then signs and notarizes releases.

| Secret | Value |
|---|---|
| `DEVELOPER_ID_CERTIFICATE` | The certificate and its private key, exported as `.p12` and base64-encoded |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | The `.p12`'s password |
| `NOTARY_KEY` | The contents of the API key's `.p8` file |
| `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` | The API key's IDs |

To sign locally instead, set `CODESIGN_IDENTITY` and `NOTARY_PROFILE` (see `scripts/release.sh`).
