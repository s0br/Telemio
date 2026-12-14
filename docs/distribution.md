# Mac builds and distribution

## Local development alpha

Use Apple Silicon, macOS 14 or newer, Xcode with the macOS 15 SDK or newer, stable Rust and FFmpeg. Select Xcode once with `DEVELOPER_DIR` or leave the active selection in place. The test, coverage, build and package scripts use that Apple Silicon Swift through `/usr/bin/xcrun`. The Rust build targets the same deployment floor and the archive linked by SwiftPM.

```sh
unset TELEMIO_DEVELOPER_ID TELEMIO_NOTARY_PROFILE
./scripts/check.sh
./scripts/build.sh
./scripts/check-timing.sh
./scripts/check-metrics.sh
./scripts/check-transcripts.sh
./scripts/run-scenarios
./scripts/package.sh
./scripts/check-package.sh
(cd dist && shasum -a 256 -c Telemio-Mac.zip.sha256 Telemio-Source.zip.sha256)
```

The default app has an **ad hoc development signature**. macOS can block the downloaded binary. Build locally if needed. Keep `dev.lietome.app` for upgrades and existing preferences. Changing that identifier or moving previously saved reviews requires a separately tested migration.

`check.sh` runs offline Python script tests, Rust tests, the C/Rust ABI probe and Swift tests. The probe checks a versioned header against the linked static library and exercises tracking and audio. Both compilers independently check field offsets, sizes, alignment and limits. Update both sides and bump the ABI version together for incompatible changes.

`package.sh` checks the app signature, entitlements, identifier, version, build number, arm64 binary, macOS deployment target, icon, permission strings and GPLv3 license. It emits local JSON signing evidence and a SHA-256 file for each ZIP. The [manifest](../scripts/release.py) admits specific files plus Swift code under the app and test targets. Update it for new tools, guides or non-Swift sources. Inspect every approved source and image for private material before shipping. Filename checks cannot establish that a screenshot is safe to publish.

`check-package.sh` compares both ZIPs against their digests and current inputs, including executable permissions. It rejects unexpected entries before extraction. It verifies the extracted app, builds and tests the extracted source in an empty scratch directory, runs the media, metrics, transcript and replay checks, and renders the chooser. It clears both signing variables for that rebuild. Run [coverage](coverage.md) separately to retain its reports. See [hardware validation](hardware-lab.md), [UI journeys](ui-journey.md) and [privacy](privacy.md) for checks that require separate evidence.

## Hosted verification and explicit alpha releases

The [workflow](../.github/workflows/verify.yml) checks pull requests, branch pushes and alpha tags on an Apple Silicon runner. It provisions FFmpeg when needed, adds Rust's matching LLVM tools, measures Swift and Rust separately, and reports changed Swift lines against the pull request base. It retains coverage reports and tested archives with checksums for seven days. Confirm an actual successful run on the intended revision. Runner availability, account limits and billing can block hosted verification independently of local results.

Pushing a **new** tag such as `v0.5.0-alpha.1` requests public prerelease publication. Use the exact version from Info.plist and only tag a commit approved for release. The release job verifies both checksums and that the tag still points at the tested commit. It attaches the tested ad hoc Mac ZIP, corresponding source ZIP and digests to a prerelease without promoting it to latest. Pull requests and branch builds have read-only repository permissions.

For a downloaded archive, keep its matching digest beside it and run `shasum -a 256 -c Telemio-Mac.zip.sha256`. Verify the expected checksum against a trusted release record. The checksum alone cannot establish provenance or notarization.

## Optional Developer ID signing and general release

Use an existing Developer ID Application identity for an explicitly authorized build. The Hardened Runtime permits audio input for opt-in microphone capture. Apple supplies a secure timestamp. Microphone access still needs user permission.

```sh
TELEMIO_DEVELOPER_ID='Developer ID Application: Your Company (TEAMID)' ./scripts/build.sh
```

To **submit to Apple** as well, use an existing notarytool keychain profile. Keep credentials out of this repository.

```sh
TELEMIO_DEVELOPER_ID='Developer ID Application: Your Company (TEAMID)' \
TELEMIO_NOTARY_PROFILE='your-existing-keychain-profile' \
./scripts/build.sh
```

This uploads the signed app, waits for acceptance, staples and validates the ticket, then replaces the previous build. After success, repeat the post-build checks above. Before general release, transfer the exact ZIP and digest to a clean Mac. Validate the approved team, ticket and Gatekeeper result there.

```sh
shasum -a 256 -c Telemio-Mac.zip.sha256
check_dir="$(mktemp -d)"
ditto -x -k Telemio-Mac.zip "$check_dir"
app="$check_dir/Telemio.app"
codesign --verify --strict "$app"
codesign -dv --verbose=4 "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=4 "$app"
```

Launch normally and check the first-run permission explanations, denial and retry for capture, audio and transcription. Test import, playback and a saved review across an upgrade. Retain redacted results, the commit, build number, matching digest and exact previous verified archives. The automated alpha job builds its own development binary.

## DMG installer, GitHub releases and in-app updates

Build a drag-to-Applications `.dmg` installer plus `dist/release.json` manifest (with SHA-256 checksums for both `.dmg` and `Telemio-Mac.zip`):

```sh
./scripts/build.sh
./scripts/package.sh
TELEMIO_RELEASE_TAG=v0.6.0 ./scripts/dmg.sh
```

### Publish a signed release

From the repository root on the release Mac, use the Developer ID certificate installed there and the existing notarization profile in Keychain. Replace the placeholders with the locally configured certificate and profile. Use the exact approved release tag; v0.6.3 is the example below:

```sh
TELEMIO_DEVELOPER_ID='Developer ID Application: Your Name (TEAMID)' \
TELEMIO_NOTARY_PROFILE='your-existing-keychain-profile' \
./scripts/publish-release.sh v0.6.3
```

The script runs checks, builds, signs and notarizes the app and DMG, verifies the package checksums, and uploads the release assets to GitHub. For a later release, replace the example tag with the approved tag matching `CFBundleShortVersionString` in `Info.plist`; verify the intended release commit before running. This command updates the assets and notes if the tag already has a GitHub Release, so only rerun an existing tag when you intend to replace it. The Keychain profile name is not a credential; keep the private key and notarization credentials out of the repository.

Inside the app, **Telemio → Check for Updates…** (and **Settings → This Mac → Software updates**) performs a manual, opt-in check against GitHub Releases (or a VPS-hosted `release.json` configured via `TelemioUpdateFeedURL` in `Info.plist` / `TELEMIO_UPDATE_URL`), verifies SHA-256 and `codesign --verify --strict`, and atomically swaps and relaunches the app.

## Rollback

Packaging preserves a changed previous Mac ZIP and companion files in a unique `dist/rollback.*` directory. This is a local convenience. Before releasing, separately archive the last known good ZIPs, their original digests and signing evidence. Keep an older copy if the settings or review format may change. Quit Telemio, verify the old digest against the release record, extract into an empty directory and repeat the signature and appropriate ticket checks above. Replace the installed app with that exact copy. Confirm preferences, review reopening, capture consent and replay before resuming use. If data compatibility is uncertain, preserve the original local data and test recovery on a copy first.
