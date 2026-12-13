# Mac builds and distribution

## Local verification

On an Apple Silicon Mac with Xcode, stable Rust and FFmpeg, run these commands from the checkout root.

```sh
./scripts/check.sh
./scripts/build.sh
./scripts/check-timing.sh
./scripts/package.sh
./scripts/check-package.sh
(cd dist && shasum -a 256 LieToMe-Mac.zip > LieToMe-Mac.zip.sha256)
```

By default the build signs locally with an ad hoc signature and makes no Apple submission. macOS can block a downloaded ad hoc build. Building the source locally is an alternative. The timing checks exercise aligned and offset media plus compressed audio. The package check verifies the binary, unpacks the source into a temporary directory, builds it again, runs tests and renders the startup screen.

## Automated alpha releases

The [verification workflow](../.github/workflows/verify.yml) checks pull requests, branch pushes and alpha tags on an Apple Silicon runner. It installs FFmpeg when absent. Successful runs retain the tested ZIP and its SHA-256 file for seven days.

Pushing a **new** tag matching `v*alpha*`, for example `v0.4.0-alpha.1`, requests public prerelease publication. Only push that tag at the intended release commit. A separate job checks the checksum and verifies that the tag still resolves to the tested commit. It uploads the existing artifact as a prerelease without moving the latest stable release. Branch and pull request builds have read-only repository permissions. The automated release uses an ad hoc signature. Apple signing credentials are never needed for CI.

To check a download, put the two assets together and run `shasum -a 256 -c LieToMe-Mac.zip.sha256` in that directory. A checksum confirms that the bytes match the published digest. It cannot establish Apple notarization.

## Optional Developer ID signing

Use an existing Developer ID Application certificate with its private key in the local keychain. Supply the full signing identity only for the intended build command. This mode uses the Hardened Runtime, enables audio input for optional microphone capture, and contacts Apple for a secure timestamp. Microphone access still requires user permission.

```sh
LIETOME_DEVELOPER_ID='Developer ID Application: Your Company (TEAMID)' ./scripts/build.sh
```

To **also submit the app to Apple** for notarization, add the name of a previously configured notarytool keychain profile. The profile points to credentials held by the keychain. Never put passwords, private keys or tokens in this repository.

```sh
LIETOME_DEVELOPER_ID='Developer ID Application: Your Company (TEAMID)' \
LIETOME_NOTARY_PROFILE='your-existing-keychain-profile' \
./scripts/build.sh
```

The build uploads the signed app, waits for acceptance, staples the ticket, and verifies it before replacing the previous build. If any step fails, resolve the error before packaging. Keep those variables scoped to this command so a clean rebuild during package testing does not submit a second copy.

Run the timing, packaging, checksum and package checks above after a successful signed build. Verify the ticket on the actual extracted ZIP before distributing a notarized artifact.

```sh
check_dir="$(mktemp -d)"
ditto -x -k dist/LieToMe-Mac.zip "$check_dir"
xcrun stapler validate "$check_dir/LieToMe.app"
codesign --verify --strict "$check_dir/LieToMe.app"
```

The signed ZIP remains local. The automated alpha workflow always builds its own artifact.
