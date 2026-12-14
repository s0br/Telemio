"""Exercise walkthrough failure gates without building, rendering or capturing media."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import replay_demo as demo


def record(kind="dialogue"):
    return dict(kind=kind, renderer="Telemio.Desk", fps=10,
                sourcePTS=[i/10 if kind == "dialogue" else (i*5//2)/25
                           for i in range(demo.SECONDS[kind]*10)],
                audioWindows=100, selectedFrames=0 if kind == "dialogue" else 64,
                accepted=sorted(demo.REACTIONS) if kind == "dialogue" else [], boxesOnly=False)


class DemoTests(unittest.TestCase):
    def test_native_controls_clock_and_reaction_proof(self):
        for kind in ("source", "dialogue"):
            sample = record(kind)
            demo.validate_take(sample, kind)
            for changed in ({"simulated": True}, {"renderer": "fake"}, {"audioWindows": 0},
                            {"sourcePTS": sample["sourcePTS"][:-1]}, {"fps": 30},
                            {"sourcePTS": [0] * len(sample["sourcePTS"])},
                            {"sourcePTS": [float("nan")] + sample["sourcePTS"][1:]}):
                with self.assertRaises(ValueError):
                    demo.validate_take({**sample, **changed}, kind)
        with self.assertRaisesRegex(ValueError, "reactions"):
            demo.validate_take({**record(), "accepted": ["interested"]}, "dialogue")
        with self.assertRaisesRegex(ValueError, "selection"):
            demo.validate_take({**record("source"), "selectedFrames": 0}, "source")

    def test_movie_requires_video_exact_duration_and_sound(self):
        video = dict(codec_type="video", width=1536, height=1030, nb_frames="300",
                     codec_name="h264", avg_frame_rate="10/1", duration="30")
        audio = dict(codec_type="audio", sample_rate="48000", codec_name="aac", duration="30")
        demo.validate_streams([video, audio], 30)
        for broken in ([video], [audio], [video, audio, audio], [{**video, "nb_frames": "299"}, audio],
                       [video, {**audio, "duration": "18"}]):
            with self.assertRaises(ValueError):
                demo.validate_streams(broken, 30)

    def test_rejects_silence_truncation_desync_and_static_ui(self):
        with self.assertRaisesRegex(ValueError, "silent"):
            demo.envelope([0] * 16000, 1)
        with self.assertRaisesRegex(ValueError, "early"):
            demo.envelope([300] * 12000, 1)
        levels = demo.envelope([2000] * 8000 + [0] * 8000, 1)
        self.assertEqual(demo.similarity(levels, levels), 1)
        with self.assertRaisesRegex(ValueError, "timeline"):
            demo.similarity(levels, list(reversed(levels)))
        frame = bytes(range(256)) * 96
        with self.assertRaisesRegex(ValueError, "movement"):
            demo.desk_changes(frame * 2, 1)
        self.assertGreater(demo.desk_changes(frame + frame[::-1], 1), 30)

    def test_never_runs_scripted_substitute_or_replaces_prior_output(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            app, output = root / "Telemio", root / "output.mp4"
            app.write_text("#!/bin/sh\nexit 0\n")
            app.chmod(0o700)
            with self.assertRaisesRegex(ValueError, "native macOS"):
                demo.native_app(app)
            output.write_bytes(b"existing")
            with self.assertRaisesRegex(ValueError, "new output"):
                demo.create(app, output, root / "report.json")
            self.assertEqual(output.read_bytes(), b"existing")
            with self.assertRaisesRegex(ValueError, "both"):
                demo.create(app, output, root / "report.json", source=output)

    def test_mux_uses_two_native_sequences_and_their_own_audio(self):
        root = Path("test")
        with patch.object(demo, "run") as execute:
            demo.mux([("source", root / "source", root / "authorized.mp4"),
                      ("dialogue", root / "dialogue", root / "fixture.mp4")], root / "demo.mp4")
        command = execute.call_args.args[0]
        graph = command[command.index("-filter_complex") + 1]
        self.assertIn("[1:a:0]", graph)
        self.assertIn("[3:a:0]", graph)
        self.assertIn("concat=n=2:v=1:a=1", graph)
        self.assertNotIn("drawtext", graph)
        self.assertIn(root / "dialogue" / "%05d.jpg", command)
