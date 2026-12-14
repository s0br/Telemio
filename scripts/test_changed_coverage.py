import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from changed_coverage import changed, expand, measure


class ChangedCoverageTests(unittest.TestCase):
    def test_protocol_requirements_have_no_executable_lines(self):
        from coverage_report import protocol_only, include_declarations, count
        import tempfile
        source = "import Foundation\n/// Contract\nprotocol Store: Sendable {\n func get(_ key: String) throws -> Data?\n}"
        self.assertTrue(protocol_only(source))
        for extra in ["let x = 1", "func f() {}", "extension Store {}", "#if DEBUG"]:
            self.assertFalse(protocol_only(source + "\n" + extra))
        self.assertFalse(protocol_only(source.replace("Data?", "Data? { nil }")))
        self.assertFalse(protocol_only(source.replace("String", "String = value()")))
        with tempfile.TemporaryDirectory() as work:
            file = Path(work) / "Store.swift"
            file.write_text(source)
            rows = {}
            self.assertEqual(include_declarations(rows, [str(file)]), [str(file)])
            self.assertEqual(rows[str(file)]["lines"], count(0, 0))
            file.write_text("func doWork() {}")
            self.assertEqual(include_declarations({}, [str(file)]), [])

    def test_replacements_and_additions(self):
        self.assertEqual(changed(["a","b","c","d"], ["a","new","c","d","added"]), {2,5})
        self.assertEqual(changed(["a","b","c"], ["a","c"]), set())
        self.assertEqual(changed([], ["r","r","r"]), {1,2,3})
        self.assertEqual(expand([[1,2],[5,5]]), {1,2,5})

    def test_unmapped_sources_and_inconsistent_denominators_stop(self):
        row = {"lines": {"total": 2}, "executableLineRanges": [[1,2]], "missedLineRanges": [[3,3]]}
        for path in ["Sources/Telemio/Invalid.swift", "../Sources/Telemio/A.swift", "/A.swift"]:
            with self.assertRaises(ValueError):
                measure({"files": {path: row}}, Path("."), 90)
        with self.assertRaises(ValueError):
            measure({"files": {}, "unmappedFiles": ["A.swift"]}, Path("."), 90)

    def test_changed_lines_by_language_reject_stale_profiles_and_record_base(self):
        import os
        import tempfile
        from changed_coverage import fingerprint, count
        original = Path.cwd()
        with tempfile.TemporaryDirectory(dir=original) as work:
            os.chdir(work)
            try:
                for language, name in [("swift", "Sources/Telemio/Analysis/Source.swift"),
                                       ("rust", "engine/src/source.rs")]:
                    path = Path(name)
                    path.parent.mkdir(parents=True)
                    path.write_text("keep\na\nb\nc\n")
                    base = Path("local")
                    old = base / path
                    old.parent.mkdir(parents=True)
                    old.write_text("keep\nreplace\n")
                    row = dict(lines=count(3, 4), executableLineRanges=[[1, 4]], missedLineRanges=[[2, 2]])
                    profile = {"files": {name: row}}
                    if language == "swift":
                        ui = Path("Sources/Telemio/UI/Labels.swift")
                        ui.parent.mkdir(parents=True)
                        ui.write_text(path.read_text())
                        profile["files"][ui.as_posix()] = row
                    profile["sourceSHA256"] = fingerprint(Path("."), language)["sha256"]
                    report = measure(profile, base, 90, language)
                    self.assertEqual(report["files"][name]["missedLineRanges"], [[2, 2]])
                    self.assertEqual(report["totals"]["nonUI"], count(2, 3))
                    self.assertEqual(report["base"], fingerprint(base, language))
                    self.assertEqual(report["status"], "belowTarget")
                    self.assertTrue(measure(profile, base, 60, language)["met"])
                    old.write_text(path.read_text())
                    self.assertEqual(measure(profile, base, 60, language)["status"], "blocked")
                    path.write_text("different")
                    with self.assertRaisesRegex(ValueError, "stale"):
                        measure(profile, base, 60, language)
            finally:
                os.chdir(original)

    def test_cli_does_not_treat_missing_or_blocked_as_a_score(self):
        import json
        import tempfile
        from unittest.mock import patch
        from changed_coverage import main
        with tempfile.TemporaryDirectory(dir=Path.cwd()) as work, patch("builtins.print"), patch("sys.stdout.write"):
            out, profile = Path(work) / "out.json", Path(work) / "profile.json"
            for data in [None, {"status": "blocked", "passedTests": 100}]:
                if data:
                    profile.write_text(json.dumps(data))
                self.assertEqual(main([work, "--language", "rust", "--profile", str(profile),
                                       "--output", str(out), "--require-target"]), 2)
                report = json.loads(out.read_bytes())
                self.assertEqual(report["status"], "blocked")
                self.assertNotIn("totals", report)


if __name__ == "__main__":
    unittest.main()
