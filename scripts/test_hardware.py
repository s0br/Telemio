import copy
import json
import runpy
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from types import SimpleNamespace

runner = Path(__file__).with_name("run-hardware")
lab = runpy.run_path(str(runner))


def trial(**changes):
    args = dict(trial="cold", source="fixture", profile="grid", count=7, scale=2, cohort="minimum",
                confirm=True, confirm_recovery=False)
    return SimpleNamespace(**dict(args, **changes))


def operator(events, route="off", displays=1):
    return dict(schemaVersion=1, trial="cold", observed=True, power="AC", lowPowerMode=False,
                displays=displays, route=route,
                runIDs=[row["runID"] for row in events if row["kind"] == "liveEnd"])


def observations(reason="operator", busy=0, lost=0, slow=0, seconds=30):
    run = str(uuid.uuid4())
    rows = []
    for i in range(1, seconds + 1):
        ui = (30 - busy) * i
        whole = dict(count=ui - lost * i, within100MS=ui - (lost + slow) * i,
                     over1000MS=0, p50UpperMS=55, p95UpperMS=150 if slow else 85)
        delivery = dict(wholeRunPTS=whole, workerCompletions=ui, timedReceipts=ui,
                        sinceLastUIReceiptMS=12, videoInFlight=0, peakVideoInFlight=1, pendingTimingDepth=2)
        for key in ("callbackToUIMS", "analysisToUIMS", "callbackToAnalysisMS", "receiptToOverlayDrawMS",
                    "framePTSToUIMS", "callbackToOverlayDrawMS"):
            delivery[key] = dict(count=min(300, ui), p50=4, p95=22)
        health = dict(observations=i, clockSamples=i, clockRegressions=0, maximumClockDriftMS=0,
                      windowMoves=0, resizes=0, displayMoves=0, visible=True, hiddenSamples=0)
        metrics = dict(schemaVersion=1, kind="live", thermal="fair", uiAnalysisCount=ui,
                       capture=dict(displayScale=2, input=i * 30, busyDrops=i * busy, delivery=delivery),
                       resources=dict(osMajor=14, osMinor=6, architecture="arm64", power="AC",
                                      lowPowerMode=False, peakResidentBytes=400, residentBytes=350),
                       features=dict(hud=True, overlay=True, pose=False, speech=False, speechHasFinal=False),
                       replayEnabled=False, elapsedSeconds=i + 0.1,
                       analysisMS=dict(count=min(300, ui), p50=10, p95=15),
                       mailbox=dict(offered=ui, received=ui, stale=0, replaced=0, pending=False))
        rows.append(dict(runID=run, schemaVersion=1, kind="liveSample", stimulus="tiles-7",
                         elapsedSeconds=float(i), second=i, metrics=metrics, health=health))
    rows.append(dict(runID=run, schemaVersion=1, kind="liveEnd", reason=reason))
    return rows


def enable_channel(row, name, hz=None):
    mic = name == "mic"
    stream = "microphone" if mic else "appAudio"
    i = row["second"]
    m = row["metrics"]
    m[stream] = dict(windows=min(120, i * 10), withLevel=10, withPitch=5)
    m["capture"][stream + "Packets"] = dict(offered=50*i, delivered=50*i-2, busyDrops=0, inFlight=1, skipped=1)
    row["health"][name] = dict(windows=i*10, audible=i*7, pitched=i*3, gaps=0, wrongSource=0,
                               tone200=i*3 if hz == 200 else 0, tone320=i*3 if hz == 320 else 0)


def reference(seconds):
    rows = observations(seconds=seconds)
    for row in rows[:-1]:
        row["stimulus"] = "movie-audio"
        m = row["metrics"]
        enable_channel(row, "app")
        m["recentVideo"] = dict(peakFaces=7, framesWithPoses=3)
        m["features"].update(pose=True, speech=True, speechHasFinal=True)
        m["replayEnabled"] = True
        m["replay"] = dict(retainedFrames=149, mediaSpanSeconds=14.8)
    return rows


def pulses(microphone=False):
    rows = observations()
    for row in rows[:-1]:
        row["stimulus"] = "flash-click"
        enable_channel(row, "app", 200)
        if microphone:
            row["metrics"]["resources"]["osMajor"] = 15
            enable_channel(row, "mic", 320)
        i = row["second"]
        row["health"]["sync"] = dict(flashes=i, clicks=i, pairs=i, within150MS=i,
                                     meanSignedMS=-18, absoluteMS=dict(count=i, over1000MS=0, p95UpperMS=35))
    return rows


class HardwareTests(unittest.TestCase):
    def status(self, rows, **changes):
        if "conditions" not in changes:
            profile = changes.get("profile", "grid")
            route = "headphones" if "audio" in lab["MATRIX"]["profiles"][profile]["features"] else "off"
            changes["conditions"] = operator(rows, route) if rows and rows[-1]["kind"] == "liveEnd" else None
        return lab["evaluate"](rows, trial(**changes))["status"]

    def test_reference_denominators_and_no_bias_from_fast_subset(self):
        self.assertEqual(self.status(observations()), "pass")
        self.assertEqual(self.status(observations(lost=2)), "blocked")
        self.assertEqual(self.status(observations(busy=9)), "fail")
        self.assertEqual(self.status(observations(slow=2)), "fail")
        self.assertEqual(self.status(observations(), confirm=False), "blocked")
        self.assertEqual(self.status(observations(), profile="hour"), "blocked")

    def test_clock_absent_thermal_switch_and_power_state(self):
        events = observations()
        for row in events[:-1]:
            row["metrics"]["capture"]["delivery"]["wholeRunPTS"] = dict(count=0, within100MS=0, over1000MS=0)
        events[-2]["metrics"]["thermal"] = "serious"
        events[-2]["metrics"]["resources"]["power"] = "battery"
        result = lab["evaluate"](events, trial())
        self.assertEqual(result["status"], "blocked")
        self.assertEqual(result["runs"][0]["thermal"]["transitions"], 1)
        self.assertEqual(result["runs"][0]["power"]["last"], "battery")
        self.assertIsNone(result["runs"][0]["pts"]["p95UpperMS"])

    def test_recovery_needs_distinct_runs_and_operator_attestation(self):
        interrupted = observations(reason="interrupted")
        self.assertEqual(self.status(interrupted), "blocked")
        self.assertEqual(self.status(interrupted + observations(), profile="recovery"), "blocked")
        self.assertEqual(self.status(interrupted + observations(), profile="recovery", confirm_recovery=True), "pass")
        with self.assertRaises(ValueError):
            self.status(interrupted + copy.deepcopy(interrupted), profile="recovery", confirm_recovery=True)

    def test_rejects_missing_and_nonmonotonic_data(self):
        rows = observations()
        self.assertEqual(self.status(rows[:-1]), "blocked")
        self.assertEqual(self.status(rows[::2]), "blocked")
        self.assertEqual(self.status(rows, count=1), "blocked")
        self.assertEqual(self.status(rows, scale=1), "blocked")
        with self.assertRaises(ValueError):
            self.status(rows[:8] + rows)
        rows[3]["metrics"]["uiAnalysisCount"] = 5000
        with self.assertRaises(ValueError):
            self.status(rows)

    def test_unsupported_and_missing_feature_evidence(self):
        self.assertEqual(self.status(observations(), profile="mic"), "ineligible")
        self.assertEqual(self.status(observations(), source="browser"), "ineligible")
        self.assertEqual(self.status(observations(), profile="pose"), "blocked")
        self.assertEqual(self.status(observations(), profile="speech"), "blocked")
        self.assertEqual(self.status(observations(), profile="replay"), "blocked")
        final = observations()[-2]["metrics"]
        self.assertEqual(self.status([final], profile="hud", source="app"), "blocked")

    def test_audio_accounting_speech_replay_and_pose_evidence(self):
        events = reference(60)
        self.assertEqual(self.status(events, profile="reference"), "pass")
        events[0]["metrics"]["replay"]["retainedFrames"] = 155
        self.assertEqual(self.status(events, profile="reference"), "fail")
        events[0]["metrics"]["capture"]["appAudioPackets"]["inFlight"] = 9
        with self.assertRaises(ValueError):
            self.status(events, profile="reference")

    def test_operator_witness_and_capture_required(self):
        rows = observations()
        self.assertEqual(self.status(rows, conditions=None), "blocked")
        record = operator(rows)
        for field, value in [("observed", False), ("power", "battery"), ("lowPowerMode", True),
                             ("trial", "warm"), ("route", "headphones"), ("runIDs", [str(uuid.uuid4())])]:
            self.assertEqual(self.status(rows, conditions=dict(record, **{field: value})), "blocked")
        del rows[6]["health"]
        self.assertEqual(self.status(rows), "blocked")
        rows = observations()
        for row in rows[:-1]:
            del row["metrics"]["capture"]["delivery"]["analysisToUIMS"]
        self.assertEqual(self.status(rows), "blocked")

    def test_stalls_queue_depth_missing_receipts_and_clock_drift(self):
        events = observations()
        d = events[5]["metrics"]["capture"]["delivery"]
        for key, value in [("peakVideoInFlight", 2), ("pendingTimingDepth", 65), ("sinceLastUIReceiptMS", 2500)]:
            old = d[key]
            d[key] = value
            self.assertEqual(self.status(events), "fail")
            d[key] = old
        events[-2]["metrics"]["elapsedSeconds"] += 0.28
        self.assertEqual(self.status(events), "fail")
        events[-2]["metrics"]["elapsedSeconds"] -= 0.28
        del events[7]["metrics"]["capture"]["delivery"]["sinceLastUIReceiptMS"]
        self.assertEqual(self.status(events), "blocked")
        events[7]["metrics"]["mailbox"]["offered"] += 1
        with self.assertRaises(ValueError):
            self.status(events)

    def test_move_between_displays_and_return(self):
        rows = observations()
        evidence = operator(rows, displays=2)
        self.assertEqual(self.status(rows, profile="move", conditions=evidence), "blocked")
        self.assertEqual(self.status(rows, profile="motion"), "blocked")
        for row in rows[:-1]:
            i = row["second"]
            row["health"]["windowMoves"] = i - 1
        self.assertEqual(self.status(rows, profile="motion"), "pass")
        for row in rows[:-1]:
            i = row["second"]
            row["health"]["displayMoves"] = int(i >= 8) + int(i >= 16)
            row["metrics"]["capture"]["displayScale"] = 1 if 8 <= i < 16 else 2
        self.assertEqual(self.status(rows, profile="move", conditions=evidence), "pass")
        self.assertEqual(self.status(rows, profile="grid"), "blocked")
        self.assertEqual(self.status(rows, profile="move"), "blocked")

    def test_hour_accelerated_clock_and_memory_growth(self):
        rows = reference(3600)
        self.assertEqual(self.status(rows, profile="hour"), "pass")
        for row in rows[-121:-1]:
            row["metrics"]["resources"].update(residentBytes=300*2**20, peakResidentBytes=301*2**20)
        self.assertEqual(self.status(rows, profile="hour"), "fail")
        self.assertEqual(self.status(rows[:700] + rows[709:], profile="hour"), "blocked")

    def test_flash_click_separation_and_missing_audio(self):
        rows = pulses()
        self.assertEqual(self.status(rows, profile="flash", count=1), "pass")
        for row in rows[:-1]:
            row["health"]["sync"]["within150MS"] = 0
        self.assertEqual(self.status(rows, profile="flash", count=1), "fail")
        rows = pulses(microphone=True)
        settings = dict(profile="separation", count=1, conditions=operator(rows, "headphones+320Hz"), cohort="current")
        self.assertEqual(self.status(rows, **settings), "pass")
        for row in rows[:-1]:
            channel = row["health"]["mic"]
            channel.update(tone200=channel["tone320"], tone320=0)
        self.assertEqual(self.status(rows, **settings), "fail")
        for row in rows[:-1]:
            row["health"]["mic"].update(audible=0, pitched=0, tone200=0)
        self.assertEqual(self.status(rows, **settings), "blocked")

    def test_external_camera_is_independent_and_bound_to_run(self):
        rows = pulses()
        self.assertEqual(self.status(rows, profile="display", count=1), "blocked")
        camera = dict(schemaVersion=1, runID=rows[0]["runID"], cameraFPS=240,
                      pairs=[[240*i, 240*i+12] for i in range(10)])
        result = lab["evaluate"](rows, trial(profile="display", count=1, conditions=operator(rows, "headphones"),
                                              external_display=camera))
        self.assertEqual(result["status"], "pass")
        self.assertEqual(result["physicalDisplayLatency"]["p95MS"], 50)
        self.assertEqual(result["runs"][0]["pts"]["p95UpperMS"], 85)
        for change in [dict(cameraFPS=30), dict(runID=str(uuid.uuid4())), dict(pairs=camera["pairs"][:-1]),
                       dict(pairs=[[4, 2]] * 12), dict(pairs=[[2, 4]] * 12)]:
            with self.assertRaises(ValueError):
                self.status(rows, profile="display", count=1, external_display=dict(camera, **change))

    def test_command_does_not_echo_unknown_private_fields(self):
        args = [sys.executable, str(runner), "--profile", "grid", "--source", "fixture", "--trial", "cold",
                "--scale", "2", "--cohort", "minimum", "--count", "7", "--confirm", "--input", "-"]
        events = observations()
        with tempfile.TemporaryDirectory() as folder:
            evidence = Path(folder) / "operator.json"
            evidence.write_text(json.dumps(dict(operator(events), secret="private")))
            self.score_from_stdin(args + ["--conditions", str(evidence)], events)
        report = subprocess.run(args, text=True, input="".join(json.dumps(row) + "\n" for row in events),
                                capture_output=True, timeout=5)
        self.assertEqual(report.returncode, 1)
        self.assertEqual(json.loads(report.stdout)["status"], "blocked")

    def score_from_stdin(self, args, events):
        for data, code in [(events, 0), ([{"secret": "private"}], 1)]:
            payload = "".join(json.dumps(dict(row, note="private")) + "\n" for row in data)
            result = subprocess.run(args, text=True, input=payload, capture_output=True, timeout=5)
            self.assertEqual(result.returncode, code)
            self.assertNotIn("private", result.stdout + result.stderr)
            self.assertEqual(json.loads(result.stdout)["physicalDisplayLatency"], "unmeasured")


if __name__ == "__main__":
    unittest.main()
