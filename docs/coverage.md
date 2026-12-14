# Swift test coverage

From the project root on a Mac with Xcode and the Rust build tools installed, run

```sh
./scripts/coverage.sh
```

The command builds the Rust archive offline, runs the SwiftPM tests with coverage in a fresh debug build directory, then exports the test profile with Xcode’s LLVM tools. It uses the Python 3 standard library included with Xcode. Install FFmpeg for the optional media fixtures. Check the test output for skipped cases.

The portable result is `.build/coverage/swift.json`. Only use it after a successful command. A build or test failure leaves the last successful report intact. The script removes its temporary build and raw profiles at exit. Project-local compiler and package caches can be reused.

## Reading the report

Schema version 1 covers Swift sources in `Sources/Telemio`. The report excludes tests, generated code and the separately built Rust engine. `totals` aggregates all mapped files. `directories` counts direct members of each directory. `files` is keyed by repository-relative path. Each metric has `covered`, `missed`, `total` and `percent`. A zero denominator gives a null percentage.

| Field | Interpretation |
| --- | --- |
| `lines` | Distinct physical lines in LLVM’s LCOV line records. A line counts once if any mapped part ran. |
| `missedLineRanges` | Per-file inclusive pairs of one-based line numbers where no mapped code ran. A pair such as `[12, 12]` identifies one line. |
| `functions` | LLVM function counts, including Swift closures. |
| `regions` | LLVM source regions. Check these alongside lines to find partial execution on a single line. |
| `llvmLines` | LLVM’s own file summary. Nested closures can produce several line mappings at one source position. |
| `unmappedFiles` | Swift files absent from the profile. Inspect these before comparing totals. Files with no mapped instructions can legitimately appear here. |

To find the ten largest gaps by physical line count, run

```sh
/usr/bin/xcrun python3 - <<'PY'
import json
from pathlib import Path
files = json.loads(Path(".build/coverage/swift.json").read_text())["files"]
for path in sorted(files, key=lambda p: -files[p]["lines"]["missed"])[:10]:
    print(files[path]["lines"]["missed"], path, files[path]["missedLineRanges"][:5])
PY
```

Keep the toolchain and fixture availability consistent when comparing changes. A line hit establishes execution only. Verify UI behavior, live permissions, real media accuracy and performance separately. Run the Rust suite with `cargo test --manifest-path engine/Cargo.toml --offline`.

## Rust test coverage

Run these from the project root. The first command checks the report parser on controlled data. The second builds and runs the engine tests offline with coverage instrumentation in a fresh, isolated target directory.

```sh
/usr/bin/xcrun python3 -B scripts/test_rust_coverage.py
./scripts/rust-coverage.sh
```

The script looks for both `llvm-cov` and `llvm-profdata` in the active Rust toolchain’s host tools directory, then alongside the first `llvm-cov` on PATH. Set `TELEMIO_RUST_LLVM_BIN` to select one tools directory explicitly. Both tools must report the LLVM version from `rustc -vV`. The preferred pair comes from the matching Rust `llvm-tools-preview` component. The script never installs tools.

Read `.build/coverage/rust.json` only in conjunction with the command’s exit status. Each invocation also archives its normalized report in `.build/coverage/rust-runs/<runID>.json`. Machine-readable output on stdout uses the same schema. Raw profiles and instrumented products stay in a temporary directory.

| Exit | Status | Meaning |
| --- | --- | --- |
| 0 | pass | Engine tests passed and every production source file has mapped lines. |
| 1 | fail | A test failed, a test was skipped, or the profile or export failed validation. |
| 2 | blocked | Required tools or files were unavailable. `passedTests` may still show a successful engine test run. |

A successful report gives distinct physical line counts and inclusive missed line ranges for each Rust module under `engine/src`. It excludes `tests.rs` and the project’s top-level `#[cfg(test)]` modules. Keep those modules in rustfmt layout with an unindented closing brace. Update the parser and its fixtures if the engine adopts another layout. Missing production modules fail the check. A blocked or failed report provides no percentage. Keep these totals separate from Swift. Once a pinned toolchain reproduces the baseline, compare changed executable lines with the last accepted report and require regression tests for newly missed behavior.

### Changed Swift lines

After running the coverage script, compare the measured source with an unmodified
base snapshot. Run from the source root. The target is 90 percent of added or
replaced executable lines outside App and UI. The all-files total includes both.
The directory rule is an approximation because some views contain logic.

    /usr/bin/xcrun python3 -B scripts/changed_coverage.py "$BASE" --require-target

The report includes per-file denominators. A missing profile, an incomplete mapping,
no eligible changed lines or a missed requested target cannot pass. Use the same
source revision that generated the profile. Review important error paths separately.

## Check changed production lines

Retain the unmodified source directory before beginning a change. Supply its path as `BASELINE` when running the commands below. Use a source tree with the same layout as the current checkout. Do not substitute the current tree.

```sh
./scripts/coverage.sh
python3 -B scripts/changed_coverage.py "$BASELINE" --language swift --output .build/coverage/swift-changed.json --require-target
./scripts/rust-coverage.sh
python3 -B scripts/changed_coverage.py "$BASELINE" --language rust --output .build/coverage/rust-changed.json --require-target
```

Inspect the baseline fingerprint, current fingerprint, missing lines by file and excluded files. A skipped device test provides no device evidence. Rust needs llvm-profdata and llvm-cov matching the exact LLVM version in `rustc -vV`. Set `TELEMIO_RUST_LLVM_BIN` only to the directory containing that matched pair. Report a blocked result if the tools are missing.
