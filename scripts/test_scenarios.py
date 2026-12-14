import os
import runpy
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
runner = runpy.run_path(str(Path(__file__).parent / "run-scenarios"))


class ScenarioTests(unittest.TestCase):
    def test_deadline(self):
        with self.assertRaises(subprocess.TimeoutExpired):
            runner["run"]([sys.executable, "-c", "import time;time.sleep(10)"], 0.1)

    def test_bad_denominators_fallback_and_seek(self):
        dist = dict(count=2, p50=1, p95=1, max=2)
        video = dict(frames=2, state="complete", boxesOnly=False, landmarkSamples=1, peakFaces=1,
                     lastPTS=0.1, analysisMS=dist, detectorMS=dist, batchDeliveryMS=dist)
        response = dict(kind="recording", schemaVersion=1, video=video, failedChecks=[], audio=dict(windows=0),
                        captions=0, labelledCaptions=0, seeks=[])
        spec = dict(expect={"frames": 2}, landmarks=True)
        runner["verify"](spec, response, 0)
        for change in [dict(schemaVersion=0), dict(video=dict(video, boxesOnly=True)),
                       dict(video=dict(video, frames=0)), dict(video=dict(video, state="failed")),
                       dict(video=dict(video, detectorMS=dict(dist, count=1))),
                       dict(failedChecks=["comparisonDecode"])]:
            with self.assertRaises(ValueError):
                runner["verify"](spec, dict(response, **change), 0)
        with self.assertRaises(ValueError):
            runner["verify"](dict(spec, seek=[[0.1, 0.1, 0]]), response, 0)
        with self.assertRaises(ValueError):
            runner["verify"](spec, response, 3)


if __name__ == "__main__":
    unittest.main()
