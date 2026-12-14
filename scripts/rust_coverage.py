"""Report instrumented production Rust separately from Swift and inline tests."""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

from coverage_report import count, ranges
from changed_coverage import fingerprint


def run(*args, env=None):
    return subprocess.run(args, env=env, stdout=subprocess.PIPE, text=True, check=True).stdout


def matches(directory, expected):
    for name in ("llvm-profdata", "llvm-cov"):
        try:
            version = run(directory / name, "--version")
        except (OSError, subprocess.CalledProcessError):
            return False
        if not re.search(r"(?m)^\s*LLVM version " + re.escape(expected) + r"(?:-rust-[^\s]+)?\s*$", version):
            return False
    return True


def tool_directory(host, version):
    override = os.environ.get("TELEMIO_RUST_LLVM_BIN")
    if override:
        candidates = [Path(override).resolve()]
    else:
        root = Path(run("rustc", "--print", "sysroot").strip())
        candidates = [root / "lib/rustlib" / host / "bin"]
        for entry in os.get_exec_path():
            candidate = Path(entry).absolute()
            if (candidate / "llvm-cov").is_file() and candidate not in candidates:
                candidates.append(candidate)
    return next((p for p in candidates if matches(p, version)), None)


def production_lines(path):
    # Engine tests live either in tests.rs or top-level cfg(test) modules.
    # Reject unfamiliar layouts instead of quietly counting test functions.
    lines = path.read_text().splitlines()
    allowed = set(range(1, len(lines) + 1))
    for i, text in enumerate(lines):
        if text.strip() != "#[cfg(test)]":
            continue
        if lines[i + 1] == "mod tests;":
            allowed.difference_update((i + 1, i + 2))
        elif re.fullmatch(r"mod \w+ \{", lines[i + 1]):
            close = lines.index("}", i + 2)
            allowed.difference_update(range(i + 1, close + 2))
        else:
            raise ValueError("unsupportedTestLayout")
    if any("#[test]" in lines[n - 1] for n in allowed):
        raise ValueError("unsupportedTestLayout")
    return len(lines), allowed


def resolve(name, paths):
    path = Path(name)
    return paths.get(path.resolve()) or paths.get((Path("engine") / path).resolve())


def production_metrics(export, paths, limits):
    # LLVM file summaries include inline tests. Use source spans in function
    # records instead. Collapse repeated instantiations by physical location,
    # counting only code regions (kind 0), never expansion / gap regions.
    functions = {p: {} for p in paths.values()}
    regions = {p: {} for p in paths.values()}
    for unit in export["data"]:
        for function in unit["functions"]:
            filenames = [resolve(name, paths) for name in function["filenames"]]
            root = None
            for span in function["regions"]:
                line, col, end, last, hits, index, _, kind = span
                if kind != 0:
                    continue
                if not 0 <= index < len(filenames) or min(line, col, last) < 1 or end < line or hits < 0:
                    raise ValueError("invalidRegion")
                path = filenames[index]
                if path is None:
                    continue
                length, allowed = limits[path]
                if end > length:
                    raise ValueError("staleSource")
                if line not in allowed:
                    continue
                key = line, col, end, last
                if root is None:
                    root = (path, key)
                regions[path][key] = regions[path].get(key, False) or hits > 0
            if root:
                path, key = root
                if function["count"] < 0:
                    raise ValueError("invalidFunction")
                functions[path][key] = functions[path].get(key, False) or function["count"] > 0
    if not all(functions.values()) or not all(regions.values()):
        raise ValueError("missingProductionRegions")
    return {"functions": functions, "regions": regions}


def normalize(trace, export=None):
    root = Path("engine/src")
    paths = {p.resolve(): p for p in root.rglob("*.rs") if p.name != "tests.rs"}
    entries = {p: {} for p in paths.values()}
    limits = {p: production_lines(p) for p in entries}
    current = None
    for record in trace.splitlines():
        if record.startswith("SF:"):
            current = resolve(record[3:], paths)
        elif record == "end_of_record":
            current = None
        elif current and record.startswith("DA:"):
            number, hits = map(int, record[3:].split(",")[:2])
            length, allowed = limits[current]
            if not 1 <= number <= length or hits < 0:
                raise ValueError("invalidLineRecord")
            if number in allowed:
                seen = entries[current]
                seen[number] = seen.get(number, False) or hits > 0
    if not entries or not all(entries.values()):
        raise ValueError("missingProductionModule")
    rows = {str(p): dict(lines=count(sum(lines.values()), len(lines)),
                         executableLineRanges=ranges(lines),
                         missedLineRanges=ranges(n for n, hit in lines.items() if not hit))
            for p, lines in entries.items()}
    total = count(sum(sum(x.values()) for x in entries.values()), sum(map(len, entries.values())))
    if not total["covered"]:
        raise ValueError("emptyProfile")
    totals = dict(lines=total)
    if export is not None:
        for metric, values in production_metrics(export, paths, limits).items():
            for path, counters in values.items():
                rows[str(path)][metric] = count(sum(counters.values()), len(counters))
            totals[metric] = count(sum(sum(x.values()) for x in values.values()), sum(map(len, values.values())))
    return dict(files=rows, totals=totals)


def measure(result, work):
    compiler = dict(line.split(": ", 1) for line in run("rustc", "-vV").splitlines() if ": " in line)
    host, version = compiler["host"], compiler["LLVM version"]
    result.update(rustc=compiler["release"], compilerLLVM=version, host=host)
    llvm = tool_directory(host, version)
    if not llvm:
        result.update(status="blocked", reason="missingMatchingLLVMTools")
        return 2
    before = fingerprint(Path("."), "rust")["sha256"]
    env = dict(os.environ, RUSTC=shutil.which("rustc") or "rustc", RUSTFLAGS="-C instrument-coverage",
               CARGO_TARGET_DIR=str(work / "target"), LLVM_PROFILE_FILE=str(work / "%p-%m.profraw"))
    env.pop("CARGO_ENCODED_RUSTFLAGS", None)
    log = run("cargo", "test", "--offline", "--locked", "--lib", "--manifest-path",
              "engine/Cargo.toml", "--target-dir", work / "target", "--message-format=json", env=env)
    tested = re.search(r"test result: ok\. ([1-9]\d*) passed; 0 failed; 0 ignored; 0 measured; 0 filtered out", log)
    if not tested:
        raise ValueError("incompleteTestRun")
    result["passedTests"] = int(tested[1])
    binaries = []
    for line in log.splitlines():
        if line.startswith("{"):
            item = json.loads(line)
            if item["reason"] == "compiler-artifact" and item["profile"]["test"] and item["executable"]:
                binaries.append(item["executable"])
    raw = sorted(work.glob("*.profraw"))
    if len(binaries) != 1 or not raw or any(not p.stat().st_size for p in raw):
        raise ValueError("missingInstrumentedOutput")
    merged = work / "rust.profdata"
    run(llvm / "llvm-profdata", "merge", "-sparse", *raw, "-o", merged)
    trace = run(llvm / "llvm-cov", "export", "-format=lcov", "-instr-profile", merged, binaries[0])
    export = run(llvm / "llvm-cov", "export", "-format=text", "-instr-profile", merged, binaries[0])
    if before != fingerprint(Path("."), "rust")["sha256"]:
        raise ValueError("sourcesChangedDuringCoverage")
    result.update(normalize(trace, json.loads(export)), status="pass", sourceSHA256=before,
                  coverageLLVM=version)
    return 0


def main():
    out = Path(".build/coverage").resolve()
    history = out / "rust-runs"
    history.mkdir(parents=True, exist_ok=True)
    result = dict(schemaVersion=2, kind="rustCoverage", runID=uuid.uuid4().hex,
                  scope="engine/src production lines, functions and code regions by unique source span", status="fail")
    with tempfile.TemporaryDirectory(dir=out) as scratch:
        work = Path(scratch)
        try:
            status = measure(result, work)
        except FileNotFoundError:
            result.update(status="blocked", reason="missingRequiredToolOrFile")
            status = 2
        except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.CalledProcessError) as error:
            print(error, file=sys.stderr)
            result["reason"] = "testOrCoverageFailed"
            status = 1
        archive = history / (result["runID"] + ".json")
        archive.write_text(json.dumps(result, sort_keys=True, indent=2) + "\n")
        shutil.copyfile(archive, work / "latest")
        (work / "latest").replace(out / "rust.json")
        print(json.dumps(result, sort_keys=True))
        return status


if __name__ == "__main__":
    sys.exit(main())
