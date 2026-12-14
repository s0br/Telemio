"""Offline tests for the Rust coverage report. Run from the project root."""
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import rust_coverage as coverage


class CoverageTests(unittest.TestCase):
    def setUp(self):
        original = Path.cwd()
        scratch = tempfile.TemporaryDirectory(dir=original / ".build" if (original / ".build").exists() else original)
        self.addCleanup(scratch.cleanup)
        self.addCleanup(os.chdir, original)
        os.chdir(scratch.name)
        src = Path("engine/src")
        src.mkdir(parents=True)
        (src / "lib.rs").write_text("mod audio;\nfn main() {}\n#[cfg(test)]\nmod tests;\n")
        (src / "tests.rs").write_text("#[test]\nfn check() {}\n")
        (src / "audio.rs").write_text(
            "fn play() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn sample() {}\n}\nfn resume() {}\n")
        self.trace = (f"SF:{src.resolve()}/lib.rs\nDA:2,1\nend_of_record\n"
                      "SF:src/audio.rs\nDA:1,0\nDA:1,1\nDA:5,1\nDA:7,0\nend_of_record\n"
                      "SF:engine/src/tests.rs\nDA:2,8\nend_of_record\n")

    def export(self):
        def function(path, lineno, hits):
            return {"filenames": [path], "count": hits, "regions": [[lineno,1,lineno,9,hits,0,0,0]]}
        return {"data": [{"functions": [
            function("src/lib.rs", 2, 1), function("src/audio.rs", 1, 0),
            function("src/audio.rs", 1, 1), function("src/audio.rs", 5, 1),
            function("src/audio.rs", 7, 0), function("src/tests.rs", 2, 1)]}]}

    def test_normalized_lines_exclude_tests_and_preserve_following_code(self):
        r = coverage.normalize(self.trace)
        self.assertEqual(r["totals"]["lines"], dict(covered=2, total=3, missed=1, percent=66.67))
        self.assertEqual(r["files"]["engine/src/audio.rs"]["missedLineRanges"], [[7, 7]])
        self.assertNotIn(str(Path.cwd()), json.dumps(r))

    def test_metrics_deduplicate_instantiations_and_exclude_test_regions(self):
        r = coverage.normalize(self.trace, self.export())
        for metric in ("lines", "regions", "functions"):
            self.assertEqual(r["totals"][metric], dict(covered=2, total=3, missed=1, percent=66.67))
        self.assertEqual(r["files"]["engine/src/audio.rs"]["executableLineRanges"], [[1, 1], [7, 7]])
        with self.assertRaises(ValueError):
            coverage.normalize(self.trace, {"data": []})
        export = self.export()
        export["data"][0]["functions"][0]["regions"][0][2] = 500
        with self.assertRaises(ValueError):
            coverage.normalize(self.trace, export)

    def test_partial_or_invalid_reports_fail(self):
        for trace in ("", self.trace.replace("audio.rs", "missing.rs"),
                      self.trace.replace("DA:7,0", "DA:8,0"), self.trace.replace(",1", ",0")):
            with self.assertRaises(ValueError):
                coverage.normalize(trace)

    def test_mismatched_tools_rejected(self):
        with patch.object(coverage, "run", side_effect=["LLVM version 23.1.5", "LLVM version 22.1.8"]):
            self.assertFalse(coverage.matches(Path("."), "23.1.5"))
        with patch.object(coverage, "run", return_value="LLVM version 23.1.5\n  Optimized build."):
            self.assertTrue(coverage.matches(Path("."), "23.1.5"))

    def test_success_preserved_after_blocked_run(self):
        def fake_run(*args, env=None):
            if args[0] == "rustc":
                return "release: 1.100.0\nhost: arch\nLLVM version: 23.1.5"
            if args[0] == "cargo":
                Path(env["LLVM_PROFILE_FILE"]).write_bytes(b"test")
                return ('{"reason":"compiler-artifact","profile":{"test":true},"executable":"unit"}\n'
                        'test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out')
            if "-format=text" in args:
                return json.dumps(self.export())
            return self.trace

        with patch.object(coverage, "run", side_effect=fake_run), patch("builtins.print"), \
                patch.object(coverage, "tool_directory", side_effect=[Path("."), None]):
            latest = Path(".build/coverage/rust.json")
            self.assertEqual(coverage.main(), 0)
            first = json.loads(latest.read_text())
            self.assertEqual(first["status"], "pass")
            self.assertEqual(coverage.main(), 2)
            blocked = json.loads(latest.read_text())
            self.assertEqual(blocked["status"], "blocked")
            self.assertNotIn("totals", blocked)
            self.assertEqual(json.loads((latest.parent / "rust-runs" / (first["runID"] + ".json")).read_text()), first)


if __name__ == "__main__":
    unittest.main()
