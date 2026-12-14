import json
import unittest
import event_diff


def trace(times, track=1, segment=0):
    return dict(schema=1, source="b"*64, frames=300,
                events=[dict(onset=t, confirmation=t+0.08, segment=segment, track=track, category="blink",
                             direction=-1, private="do not export") for t in times],
                samples=[dict(at=t, segment=segment, track=track, signal="landmarks") for t in times])


class TraceTests(unittest.TestCase):
    def test_one_to_one_minimum_cost_and_redaction(self):
        result = event_diff.compare(trace([1,1.1,2]), trace([1.12,2.25]))
        self.assertEqual(result["totals"],{"matched":2,"baselineOnly":1})
        self.assertEqual(result["rows"][0]["baseline"][0],1)
        self.assertIsNone(result["rows"][0]["candidateSignal"])
        self.assertNotIn("do not export",json.dumps(result))

    def test_no_identity_or_segment_bridge(self):
        for dest in (trace([1],track=2),trace([1],segment=2),trace([1.251])):
            self.assertEqual(event_diff.compare(trace([1]),dest)["totals"],{"candidateOnly":1,"baselineOnly":1})

    def test_invalid_inputs_cannot_pass(self):
        for override in ({"frames": 301},{"source":"c"*64},{"samples":[]},{"events":[{}]}):
            bad=trace([1])
            bad.update(override)
            with self.assertRaises(ValueError):
                event_diff.compare(trace([1]),bad)
