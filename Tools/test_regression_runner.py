import json
from pathlib import Path
import sys
import tempfile
import unittest
import regression_runner as r


class RunnerTests(unittest.TestCase):
    def test_resume_and_provenance(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            commands = [[sys.executable, "-c", "print('ok')"],
                        [sys.executable, "-c", "from pathlib import Path; exit(0 if Path('yes').exists() else 3)"]]
            self.assertEqual(r.run(p,p,"a",commands),1)
            with self.assertRaises(ValueError):
                r.run(p,p,"b",commands,resume=True)
            (p/"yes").touch()
            self.assertEqual(r.run(p,p,"a",commands,resume=True),0)
            records=json.loads((p/"result.json").read_text())["attempts"]
            self.assertEqual([x["returnCode"] for x in records],[0,3,0])
            (p/records[0]["log"]).write_text("wrong")
            with self.assertRaises(ValueError):
                r.run(p,p,"a",commands,resume=True)
            (p/"result.json").write_text("{}")
            with self.assertRaises(ValueError):
                r.run(p,p,"a",commands,resume=True)

    def test_watchdog(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)
            self.assertEqual(r.run(p,p,"t",[[sys.executable,"-c","import time; time.sleep(5)"]],timeout=0.1),1)
            self.assertEqual(json.loads((p/"result.json").read_text())["attempts"][0]["status"],"timeout")
