# Testing Telemio

The most useful report includes a timestamp, the input format and the exact gap between what you saw or heard and what the app drew. Use [the issue forms](https://github.com/s0br/Telemio/issues/new/choose). Keep private recordings, screenshots, names, transcripts, credentials and meeting links out of public issues.

## Cases worth testing

- A face disappears, a speaker tile moves or a gallery cuts to full screen. Check when the old box clears and whether a new track calibrates.
- A clip starts with silence, has an offset audio track or uses variable frame timing. Compare the same consonant at normal speed, at quarter speed and after a backward seek.
- A window is resized, minimized or closed while the overlay is active. Verify the overlay clears and audio capture stops when requested.
- A voice drops below the noise threshold. Look for missing pitch samples rather than a flat line at zero.

## Development

Use an Apple Silicon Mac, Xcode with the macOS 15 SDK or later, and stable Rust with Cargo. Run from the repository root.

```sh
./scripts/check.sh
./scripts/build.sh
./scripts/check-timing.sh
./scripts/package.sh
./scripts/check-package.sh
```

The last three checks include packaging and media verification. The timing scripts use an installed FFmpeg. The app never installs FFmpeg.

Keep presentation times in seconds and face coordinates normalized to the upright image. Keep missing data distinct from a real zero. Avoid changing capture defaults, adding network requests or persisting extra data without documenting the choice. A change to detection or alignment should include a regression test and a description of the footage used, with permission for anything shared.

Code is distributed under [GPLv3 only](LICENSE).
