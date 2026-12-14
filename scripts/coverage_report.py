"""Reduce SwiftPM/LLVM exports to portable counts and unexecuted line ranges."""
import json
import re
import sys
from pathlib import Path

SOURCE = Path("Sources/Telemio")
METRICS = ("lines", "functions", "regions", "llvmLines")


def count(covered, total):
    if not (0 <= covered <= total):
        raise ValueError("Inconsistent coverage counts")
    return dict(covered=covered, total=total, missed=total - covered,
                percent=round(100 * covered / total, 2) if total else None)


def ranges(numbers):
    result = []
    for n in sorted(numbers):
        if result and n == result[-1][1] + 1:
            result[-1][1] = n
        else:
            result.append([n, n])
    return result


def totals(rows):
    return {key: count(sum(row[key]["covered"] for row in rows),
                       sum(row[key]["total"] for row in rows)) for key in METRICS}


def protocol_only(text):
    """LLVM omits type requirements. Fail closed for unfamiliar syntax."""
    lines = [s.strip() for s in text.splitlines() if s.strip() and not s.strip().startswith("//")]
    while lines and re.fullmatch(r"import \w+", lines[0]):
        lines.pop(0)
    if len(lines) < 3 or not re.fullmatch(r"protocol \w+(?:\s*:\s*\w+)?\s*\{", lines[0]):
        return False
    if lines[-1] != "}":
        return False
    return all(re.fullmatch(r"func \w+\([\w\s:,?]*\)(?: throws)?(?: -> \w+\??)?", s) for s in lines[1:-1])


def include_declarations(rows, unmapped):
    # Explicitly account for zero executable lines without crediting a hit.
    declarations = []
    for path in sorted(unmapped):
        if not protocol_only(Path(path).read_text()):
            continue
        rows[path] = {key: count(0, 0) for key in METRICS}
        rows[path].update(executableLineRanges=[], missedLineRanges=[], declarationOnly=True)
        declarations.append(path)
    return declarations


def report(swiftpm, lcov):
    paths = {p.resolve(): p.as_posix() for p in SOURCE.rglob("*.swift")}
    mapped = {}
    for unit in json.loads(swiftpm.read_text())["data"]:
        for file in unit["files"]:
            path = paths.get(Path(file["filename"]).resolve())
            if path is None:
                continue
            if path in mapped:
                raise ValueError(f"Duplicate coverage mapping for {path}")
            mapped[path] = file["summary"]

    # DA records use physical source coordinates. LF/LH and LLVM summaries
    # can count the same line repeatedly in nested Swift closures.
    lines = {}
    path = None
    with lcov.open() as records:
        for line in records:
            if line.startswith("SF:"):
                path = paths.get(Path(line[3:].rstrip()).resolve())
                if path is not None:
                    lines.setdefault(path, {})
            elif path is not None and line.startswith("DA:"):
                number, hits = map(int, line[3:].split(",")[:2])
                if number <= 0 or hits < 0:
                    raise ValueError(f"Invalid line count for {path}")
                lines[path][number] = lines[path].get(number, False) or hits > 0
            elif line.startswith("end_of_record"):
                path = None

    rows = {}
    for path, summary in sorted(mapped.items()):
        hits = lines.get(path, {})
        if not hits and summary["lines"]["count"]:
            raise ValueError(f"Missing line records for {path}")
        row = {"lines": count(sum(hits.values()), len(hits)),
               "executableLineRanges": ranges(hits),
               "missedLineRanges": ranges(n for n, hit in hits.items() if not hit)}
        for key in ("functions", "regions", "lines"):
            data = summary[key]
            row["llvmLines" if key == "lines" else key] = count(data["covered"], data["count"])
        rows[path] = row
    declarations = include_declarations(rows, set(paths.values()) - set(rows))
    summed = totals(rows.values())
    if not summed["lines"]["covered"]:
        raise ValueError("No covered application lines found")
    groups = {str(Path(p).parent) for p in rows}
    return dict(schemaVersion=1, scope="SwiftPM debug tests, Sources/Telemio only",
                totals=summed, files=rows, declarationOnlyFiles=declarations,
                unmappedFiles=sorted(set(paths.values()) - set(rows)),
                directories={g: totals([r for p, r in rows.items() if str(Path(p).parent) == g])
                             for g in sorted(groups)})


if __name__ == "__main__":
    source, trace, output = map(Path, sys.argv[1:])
    result = report(source, trace)
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    for metric, data in result["totals"].items():
        percent = data["percent"]
        label = f"{percent}%" if percent is not None else "n/a"
        print(f"{metric}: {data['covered']} / {data['total']} ({label})")
    for name in result["unmappedFiles"]:
        print(f"No LLVM mapping: {name}", file=sys.stderr)
    files = result["files"]
    print("Most unexecuted lines")
    for name in sorted(files, key=lambda p: -files[p]["lines"]["missed"])[:10]:
        print(f"{files[name]['lines']['missed']:5}  {name}")
