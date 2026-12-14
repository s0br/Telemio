import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import scenario_client as client


class ScenarioTests(unittest.TestCase):
    def setUp(self):
        self.plan = {"schemaVersion": 1, "steps": [
            {"op": "open", "value": "pattern"}, {"op": "seek", "seconds": 1.54,
            "expect": {"playhead": 1.54, "framePTS": 1.5}},
            {"op": "save"}, {"op": "reopen"}, {"op": "replace", "value": "alternate"}, {"op": "stop"}]}
        self.replies = []
        for seq, (step, gen) in enumerate(zip(self.plan["steps"], [1, 1, 1, 2, 3, 4]), 1):
            self.replies.append({"schemaVersion": 1, "sequence": seq, "op": step["op"],
                "generation": gen, "status": "passed", "playhead": 1.54, "framePTS": 1.5,
                "mediaHash": ("a" if seq < 5 else "c") * 64, "archiveHash": "b" * 64})

    def encode(self, items):
        return "\n".join(json.dumps(i) for i in items).encode()

    def test_reference_manifest(self):
        plan = json.loads(client.DEFAULT.read_bytes())
        rows = [json.loads(line) for line in client.commands(plan).splitlines()]
        self.assertEqual(set(r["op"] for r in rows), client.OPS)
        self.assertEqual(rows[0]["generation"], 0)
        self.assertEqual(rows[-1]["generation"], 3)
        self.assertTrue(all("expect" not in row for row in rows))

    def test_closed_transport(self):
        for invalid in ({"op": "live"}, {"op": "assistant"}, {"op":"play","path":"../private.mov"},
                        {"op":"play","generation":0}, {"op":"open","value":"../../private.mov"}):
            plan = {"schemaVersion": 1, "steps": [self.plan["steps"][0], invalid, {"op":"stop"}]}
            with self.assertRaises(ValueError):
                client.commands(plan)
        self.plan["steps"][0]["value"] = "/private.mov"
        with self.assertRaises(ValueError):
            client.commands(self.plan)

    def test_evidence_and_protocol(self):
        rows = self.replies
        self.assertEqual(len(client.validate(self.plan, self.encode(rows))), 6)
        for i, field, value in [(0, "status", "failed"), (1, "framePTS", 1.54),
                                (1, "playhead", 0.1), (1, "sequence", 4), (2, "archiveHash", None),
                                (3, "mediaHash", "e"*64), (3, "archiveHash", "e"*64),
                                (4, "mediaHash", "a"*64), (5, "generation", 3)]:
            case = [dict(row) for row in rows]
            case[i][field] = value
            with self.assertRaises(ValueError):
                client.validate(self.plan, self.encode(case))
        for case in (rows[:-1], rows + rows[:1]):
            with self.assertRaises(ValueError):
                client.validate(self.plan, self.encode(case))


if __name__ == "__main__":
    unittest.main()
