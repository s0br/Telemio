#!/usr/bin/env python3
"""Count executable line additions and replacements against a named source snapshot."""
import argparse
import difflib
import hashlib
import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True
from coverage_report import SOURCE, count, ranges

ROOTS = {"swift": (SOURCE, "*.swift"), "rust": (Path("engine/src"), "*.rs")}


def sources(root, language):
    source, glob = ROOTS[language]
    return sorted(p.relative_to(root) for p in (root / source).rglob(glob)
                  if not (language == "rust" and p.name == "tests.rs"))


def fingerprint(root, language):
    digest = hashlib.sha256()
    paths = sources(root, language)
    if not paths:
        raise ValueError("missingSourceSnapshot")
    for path in paths:
        digest.update(path.as_posix().encode("utf-8") + b"\0")
        digest.update(hashlib.sha256((root / path).read_bytes()).digest())
    return {"name": root.resolve().name, "files": len(paths), "sha256": digest.hexdigest()}


def expand(intervals, limit=None):
    result = set()
    for a, b in intervals:
        if not 1 <= a <= b or (limit is not None and b > limit):
            raise ValueError("invalidLineRange")
        result.update(range(a, b + 1))
    return result


def changed(previous, current):
    diff = difflib.SequenceMatcher(None, previous, current, autojunk=False)
    return {n for tag, _, _, a, b in diff.get_opcodes() if tag in ("replace", "insert")
            for n in range(a + 1, b + 1)}


def measure(data, base, target, language="swift"):
    source = ROOTS[language][0]
    if data.get("status", "pass") != "pass" or not data.get("files") or data.get("unmappedFiles"):
        raise ValueError("incompleteProfile")
    paths = sources(Path("."), language)
    if {p.as_posix() for p in paths} != set(data["files"]):
        raise ValueError("unmappedOrUnexpectedSource")
    reference = fingerprint(base, language)
    current = fingerprint(Path("."), language)
    if data.get("sourceSHA256") != current["sha256"]:
        raise ValueError("staleOrUnidentifiedProfile")
    groups = {"all": [], "nonUI": []}
    files = {}
    for path in paths:
        name = path.as_posix()
        row = data["files"][name]
        old = base / name
        lines = path.read_text().splitlines()
        executable = expand(row["executableLineRanges"], len(lines))
        missing = expand(row["missedLineRanges"], len(lines))
        if row["lines"] != count(len(executable - missing), len(executable)) or not missing <= executable:
            raise ValueError("lineDenominatorsDiffer")
        selected = executable & changed(old.read_text().splitlines() if old.exists() else [], lines)
        if not selected:
            continue
        sample = count(len(selected - missing), len(selected))
        non_ui = language == "rust" or path.relative_to(source).parts[0] not in ("App", "UI")
        files[name] = dict(sample, nonUI=non_ui, executableLineRanges=ranges(selected),
                           missedLineRanges=ranges(selected & missing))
        groups["all"].append(sample)
        if non_ui:
            groups["nonUI"].append(sample)
    totals = {k: count(sum(row["covered"] for row in rows), sum(row["total"] for row in rows))
              for k, rows in groups.items()}
    n = totals["nonUI"]
    met = bool(n["total"] and 100*n["covered"] >= target*n["total"])
    scope = "Executable additions and replacements. " + (
        "nonUI excludes App/ and UI/." if language == "swift" else "Production Rust only. Excludes tests.")
    result = dict(schemaVersion=2, language=language, scope=scope, base=reference, source=current,
                  totals=totals, files=files, target=target, met=met,
                  status="pass" if met else "belowTarget")
    if not n["total"]:
        result.update(status="blocked", reason="noChangedExecutableNonUILines")
    return result


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("base", type=Path)
    parser.add_argument("--language", choices=sorted(ROOTS), default="swift")
    parser.add_argument("--profile", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--target", type=float, default=90)
    parser.add_argument("--require-target", action="store_true")
    args = parser.parse_args(argv)
    if not 0 <= args.target <= 100:
        parser.error("Choose a percentage from 0 to 100.")
    profile = args.profile or Path(".build/coverage") / (args.language + ".json")
    if args.output and profile.resolve() == args.output.resolve():
        parser.error("Write changed coverage to a separate file.")
    try:
        data = json.loads(profile.read_bytes())
        report = measure(data, args.base, args.target, args.language)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(error, file=sys.stderr)
        report = dict(schemaVersion=2, language=args.language, status="blocked", met=False,
                      reason="missingOrInvalidProfileOrBase", target=args.target,
                      base={"name": args.base.resolve().name})
        try:
            report["base"] = fingerprint(args.base, args.language)
        except (OSError, ValueError):
            pass
    payload = json.dumps(report, sort_keys=True, indent=2) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(payload)
    sys.stdout.write(payload)
    if report["status"] == "blocked":
        return 2
    return int(args.require_target and not report["met"])


if __name__ == "__main__":
    sys.exit(main())
