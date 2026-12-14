"""Compare two private, short development-clip traces, never a truth score.

Use "harness" to emit identical opt-in code into both *diagnostic copies*:
  python3 Tools/event_diff.py harness > Tests/TelemioTests/DiagnosticTraceTests.swift
Build each with its own matching Rust archive. Select DiagnosticTraceTests,
set TELEMIO_TRACE_CLIP to the same approved local clip and TELEMIO_TRACE_OUT
to a new private file per run. Run "compare old.json new.json".
"""
import argparse
import collections
import json
import math
from pathlib import Path
import re


HARNESS = r'''import CryptoKit
import Foundation
import XCTest
@testable import Telemio

final class DiagnosticTraceTests: XCTestCase {
    func testMotionTrace() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["TELEMIO_TRACE_CLIP"], let dest = env["TELEMIO_TRACE_OUT"] else {
            throw XCTSkip("Only run with an explicit development clip and output.")
        }
        let url = URL(fileURLWithPath: path)
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        guard bytes.count <= 128 * 1024 * 1024 else { throw FrameExport.Failure.invalid }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var events = [[String: Any]](), samples = [[String: Any]]()
        var segments = [UInt64: Int]()
        var frameCount = 0
        try await Analyzer.scan(url, through: 60) { batch in
            for frame in batch.frames {
                frameCount += 1
                let epoch = frame.sourceEpoch ?? 0
                if segments[epoch] == nil { segments[epoch] = segments.count }
                for face in frame.faces {
                    let state = !face.hasLandmarks ? "boxes" : face.quality < 0.5 ? "weak" : "landmarks"
                    samples.append(["segment": segments[epoch]!, "track": face.id, "at": frame.time, "signal": state])
                }
            }
            for event in batch.events {
                events.append(["segment": segments[event.sourceEpoch] ?? -1, "track": event.track,
                               "onset": event.start, "confirmation": event.confirmation,
                               "category": event.category.rawValue, "direction": event.change < 0 ? -1 : 1])
            }
        }
        XCTAssertGreaterThan(frameCount, 0)
        let doc: [String: Any] = ["schema": 1, "source": digest, "frames": frameCount,
                                 "samples": samples, "events": events]
        try JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys])
            .write(to: URL(fileURLWithPath: dest), options: .withoutOverwriting)
    }
}
'''


def _require(valid):
    if not valid:
        raise ValueError("Missing or inconsistent trace data")


def _seconds(t):
    return type(t) in (int, float) and math.isfinite(t) and 0 <= t <= 61


def _index(doc):
    _require(doc.get("schema") == 1 and re.fullmatch("[0-9a-f]{64}", doc.get("source", "")))
    _require(type(doc.get("frames")) is int and doc["frames"] > 0)
    groups, samples = collections.defaultdict(list), collections.defaultdict(list)
    for kind in ("samples", "events"):
        _require(isinstance(doc.get(kind), list))
        for row in doc[kind]:
            _require(type(row.get("track")) is int and row["track"] > 0)
            _require(type(row.get("segment")) is int and row["segment"] >= 0)
            key = row["segment"], row["track"]
            if kind == "samples":
                _require(_seconds(row.get("at")) and row.get("signal") in ("boxes", "weak", "landmarks"))
                samples[key].append((row["at"], row["signal"]))
            else:
                _require(_seconds(row.get("onset")) and _seconds(row.get("confirmation")))
                _require(row["confirmation"] >= row["onset"] and row.get("direction") in (-1, 1))
                _require(row.get("category") in {
                    "blink", "headShake", "headNod", "mouth", "brow", "eye", "sustainedOpening",
                    "pupilShift", "eyeAsymmetry", "browAsymmetry", "lipWidth", "lipThinning",
                    "mouthOpeningCycle", "lean", "shoulderSlope", "handNearFace", "wristMovement"
                })
                groups[key + (row["category"], row["direction"])].append((row["onset"],row["confirmation"]))
    _require(any(signal == "landmarks" for values in samples.values() for _, signal in values))
    return groups, samples


def _pairs(a, b, tolerance):
    """Maximum monotonic pairing, then minimum total onset difference."""
    _require(len(a) * len(b) <= 500000)
    table = [[(0, 0.0, "") for _ in range(len(b) + 1)] for _ in range(len(a) + 1)]
    for i, x in enumerate(a, 1):
        for j, y in enumerate(b, 1):
            options = [table[i-1][j][:2] + ("a",), table[i][j-1][:2] + ("b",)]
            distance = abs(x[0]-y[0])
            if distance <= tolerance + 1e-9:
                count, cost, _ = table[i-1][j-1]
                options.append((count + 1, cost - distance, "pair"))
            table[i][j] = max(options)
    i, j = len(a), len(b)
    rows = []
    while i or j:
        how = table[i][j][2] if i and j else ("a" if i else "b")
        rows.append((a[i-1] if how != "b" else None, b[j-1] if how != "a" else None))
        i -= int(how != "b")
        j -= int(how != "a")
    return reversed(rows)


def _signal(samples, key, onset):
    # Diagnostic nearest *observed* sample, not a claim of class eligibility.
    delta, state = min(((abs(t-onset), s) for t,s in samples.get(key[:2], ())), default=(math.inf, None))
    return state if delta <= 0.050 else None


def compare(before, after, tolerance_ms=250):
    _require(0 <= tolerance_ms <= 1000)
    a, left = _index(before)
    b, right = _index(after)
    _require(before["source"] == after["source"] and before["frames"] == after["frames"])
    rows = []
    for key in sorted(set(a) | set(b)):
        for old, new in _pairs(sorted(a[key]), sorted(b[key]), tolerance_ms / 1000):
            base = old or new
            cand = new or old
            rows.append(dict(segment=key[0], track=key[1], category=key[2], direction=key[3],
                             baseline=old, candidate=new, baselineSignal=_signal(left,key,base[0]),
                             candidateSignal=_signal(right,key,cand[0]),
                             status="matched" if old and new else "candidateOnly" if new else "baselineOnly"))
    return dict(schema=1, purpose="diagnosticOnly", toleranceMS=tolerance_ms,
                note="Clip-local track ordinals can differ. Review unmatched events against the recording.",
                times=["onsetSeconds", "confirmationSeconds"],
                totals=dict(collections.Counter(r["status"] for r in rows)), rows=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="mode", required=True)
    sub.add_parser("harness")
    cmp = sub.add_parser("compare")
    cmp.add_argument("baseline",type=Path)
    cmp.add_argument("candidate",type=Path)
    cmp.add_argument("--tolerance-ms", type=int, default=250)
    args = parser.parse_args()
    if args.mode == "harness":
        print(HARNESS)
    else:
        try:
            result = compare(json.loads(args.baseline.read_text()), json.loads(args.candidate.read_text()),
                             args.tolerance_ms)
        except (ValueError, TypeError, KeyError, AttributeError, OSError, OverflowError):
            parser.error("Invalid or unavailable inputs. Use matched diagnostic traces with landmarks.")
        print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
