#!/usr/bin/env python3
"""Unit tests for Tools/accuracy_workflow.py (blind dual-review, adjudication & redacted export)."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import accuracy_workflow as wf  # noqa: E402


class AccuracyWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.registry = self.root / "splits_registry.json"
        self.media_a = self.root / "clip_a.mp4"
        self.media_b = self.root / "clip_b.mp4"
        self.media_a.write_bytes(b"synthetic-local-media-bytes-A-1234567890")
        self.media_b.write_bytes(b"synthetic-local-media-bytes-B-0987654321")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_init_and_participant_disjoint_split_freeze(self) -> None:
        pa, pb = wf.init_blind_templates(
            media_path=self.media_a,
            out_dir=self.root / "work",
            call_id="call_dev_01",
            split="dev",
            person_ids=["person_01", "person_02"],
            registry_path=self.registry,
            duration_seconds=32.0,
        )
        self.assertTrue(pa.is_file() and pb.is_file())
        doc_a = json.loads(pa.read_text(encoding="utf-8"))
        self.assertEqual(doc_a["mediaSha256"], wf.sha256_file(self.media_a))
        self.assertEqual(doc_a["labelProvenance"], "independent_human_blind")
        self.assertTrue(doc_a["blindedToTelemioOutput"])
        self.assertEqual(doc_a["categories"], list(wf.SUPPORTED_VISUAL_CLASSES))

        # Same person in holdout MUST be rejected (participant leakage!).
        with self.assertRaises(wf.WorkflowError):
            wf.init_blind_templates(
                media_path=self.media_b,
                out_dir=self.root / "work",
                call_id="call_holdout_01",
                split="holdout",
                person_ids=["person_02", "person_03"],
                registry_path=self.registry,
            )

        # Same media digest in holdout MUST be rejected!
        with self.assertRaises(wf.WorkflowError):
            wf.init_blind_templates(
                media_path=self.media_a,
                out_dir=self.root / "work",
                call_id="call_holdout_dup",
                split="holdout",
                person_ids=["person_99"],
                registry_path=self.registry,
            )

        # Disjoint persons and distinct media in holdout SUCCEED.
        wf.init_blind_templates(
            media_path=self.media_b,
            out_dir=self.root / "work",
            call_id="call_holdout_01",
            split="holdout",
            person_ids=["person_03", "person_04"],
            registry_path=self.registry,
        )
        wf.assert_registry_disjoint(wf.load_split_registry(self.registry))

    def test_provenance_and_blinding_enforcement_rejects_non_human_sources(self) -> None:
        pa, pb = wf.init_blind_templates(
            media_path=self.media_a,
            out_dir=self.root / "work",
            call_id="call_dev_01",
            split="dev",
            person_ids=["person_01"],
            registry_path=self.registry,
            duration_seconds=10.0,
        )
        doc_a = json.loads(pa.read_text(encoding="utf-8"))
        # Placeholder reviewerId must fail.
        with self.assertRaises(wf.WorkflowError):
            wf.validate_blind_annotation(doc_a)

        doc_a["reviewerId"] = "human_rev_1"
        wf.validate_blind_annotation(doc_a, expected_sha256=wf.sha256_file(self.media_a))

        # Forbidden provenance tags MUST fail.
        for bad in ("telemio", "telemio_output", "agent_consensus", "consensus", "ai_model", "model", "synthetic", ""):
            tampered = dict(doc_a, labelProvenance=bad)
            with self.assertRaises(wf.WorkflowError, msg=f"Accepted forbidden provenance {bad!r}"):
                wf.validate_blind_annotation(tampered)

        # Missing provenance or unblinded or synthetic flag MUST fail.
        no_prov = dict(doc_a)
        del no_prov["labelProvenance"]
        with self.assertRaises(wf.WorkflowError):
            wf.validate_blind_annotation(no_prov)
        with self.assertRaises(wf.WorkflowError):
            wf.validate_blind_annotation(dict(doc_a, blindedToTelemioOutput=False))
        with self.assertRaises(wf.WorkflowError):
            wf.validate_blind_annotation(dict(doc_a, syntheticEngineeringOnly=True))

        # Real name instead of anonymous P1 participant ID MUST fail.
        bad_part = dict(doc_a, events=[{"category": "blink", "start": 1.0, "participant": "Alice Smith"}])
        with self.assertRaises(wf.WorkflowError):
            wf.validate_blind_annotation(bad_part)

    def test_blind_compare_conflict_flagging_and_adjudication_export(self) -> None:
        pa, pb = wf.init_blind_templates(
            media_path=self.media_a,
            out_dir=self.root / "work",
            call_id="call_dev_02",
            split="dev",
            person_ids=["person_10", "person_11"],
            registry_path=self.registry,
            duration_seconds=20.0,
        )
        tile_l = {"x": 0.0, "y": 0.0, "width": 0.5, "height": 1.0}
        tile_l_shift = {"x": 0.02, "y": 0.0, "width": 0.48, "height": 1.0}
        tile_r = {"x": 0.5, "y": 0.0, "width": 0.5, "height": 1.0}

        ra = json.loads(pa.read_text(encoding="utf-8"))
        rb = json.loads(pb.read_text(encoding="utf-8"))
        ra["reviewerId"] = "human_rev_a"
        rb["reviewerId"] = "human_rev_b"
        ra["events"] = [
            {"category": "blink", "start": 2.00, "tile": tile_l, "participant": "P1"},
            {"category": "blink", "start": 5.00, "tile": tile_l, "participant": "P1"},  # 180ms diff -> conflict
            {"category": "headNod", "start": 8.00, "tile": tile_r, "participant": "P2"},  # only in A -> conflict
        ]
        rb["events"] = [
            {"category": "blink", "start": 2.04, "tile": tile_l_shift, "participant": "P1"},  # clean agreement
            {"category": "blink", "start": 5.18, "tile": tile_l, "participant": "P1"},  # 180ms diff -> conflict
            {"category": "headShake", "start": 11.00, "tile": tile_r, "participant": "P2"},  # only in B -> conflict
        ]
        ra["trackAnnotations"] = [
            {"participant": "P1", "start": 0.0, "end": 20.0, "tile": tile_l, "cutEpoch": 0},
            {"participant": "P2", "start": 0.0, "end": 20.0, "tile": tile_r, "cutEpoch": 0},
        ]
        rb["trackAnnotations"] = [
            {"participant": "P1", "start": 0.0, "end": 20.0, "tile": tile_l_shift, "cutEpoch": 0},
            {"participant": "P2", "start": 0.0, "end": 20.0, "tile": tile_r, "cutEpoch": 0},
        ]
        ra["conditions"] = [{"kind": "control", "start": 0.0, "end": 10.0}, {"kind": "occlusion", "start": 10.0, "end": 20.0}]
        ra["speech"] = [{"start": 1.0, "end": 6.0, "speaker": 1}, {"start": 6.5, "end": 12.0, "speaker": 2}]

        # Same reviewerId on both A and B MUST fail.
        with self.assertRaises(wf.WorkflowError):
            wf.compare_reviewers(ra, dict(rb, reviewerId="human_rev_a"))

        cmp_res = wf.compare_reviewers(ra, rb, expected_sha256=wf.sha256_file(self.media_a))
        blink_row = next(r for r in cmp_res["agreement"] if r["category"] == "blink")
        self.assertEqual(blink_row["matched"], 2)
        self.assertAlmostEqual(blink_row["onsetF1"], 1.0)
        self.assertAlmostEqual(blink_row["meanAbsoluteDifferenceMS"], 110.0)
        self.assertGreater(blink_row["meanTileIoU"], 0.95)
        self.assertEqual(cmp_res["conflictCount"], 3)
        self.assertEqual(len(cmp_res["autoAgreedEvents"]), 1)

        # Missing resolution for any conflict MUST fail adjudication.
        incomplete_dec = {
            "labelProvenance": "independent_human_dual_blind",
            "blindedToTelemioOutput": True,
            "adjudicatorId": "human_adj_1",
            "resolutions": [{"conflictId": cmp_res["conflicts"][0]["conflictId"], "action": "keep_a"}],
        }
        with self.assertRaises(wf.WorkflowError):
            wf.adjudicate_annotations(ra, rb, incomplete_dec)

        # Full human adjudication produces Telemio --validate & --validate-voice references.
        full_dec = {
            "labelProvenance": "independent_human_dual_blind",
            "blindedToTelemioOutput": True,
            "adjudicatorId": "human_adj_1",
            "resolutions": [
                {"conflictId": cmp_res["conflicts"][0]["conflictId"], "action": "keep_a"},
                {"conflictId": cmp_res["conflicts"][1]["conflictId"], "action": "keep_a"},
                {"conflictId": cmp_res["conflicts"][2]["conflictId"], "action": "drop"},
            ],
        }
        bundle = wf.adjudicate_annotations(ra, rb, full_dec, expected_sha256=wf.sha256_file(self.media_a))
        vis = bundle["visualReference"]
        self.assertEqual(vis["labelProvenance"], "independent_human_dual_blind")
        self.assertEqual(len(vis["events"]), 3)
        self.assertEqual(len(vis["reviewers"]["first"]), 3)
        self.assertEqual(len(vis["reviewers"]["second"]), 3)
        self.assertEqual(len(vis["trackAnnotations"]), 2)
        self.assertEqual(bundle["voiceReference"]["speech"], ra["speech"])

    def test_scorecard_blocked_without_human_labels_and_keeps_synthetic_separate(self) -> None:
        sc = wf.export_accuracy_scorecard(
            call_records=[],
            synthetic_checks=[{"id": "synth_diar", "metrics": {"baselineDER": 0.43, "candidateDER": 0.04}}],
        )
        self.assertEqual(sc["status"], "BLOCKED")
        self.assertFalse(sc["independentLabelsVerified"])
        self.assertTrue(sc["syntheticKeptSeparate"])
        self.assertEqual(len(sc["syntheticEngineeringChecks"]), 1)
        self.assertFalse(sc["syntheticEngineeringChecks"][0]["countsTowardRealWorldAccuracy"])

        # Attempting to inject synthetic check as a real call record MUST raise.
        with self.assertRaises(wf.WorkflowError):
            wf.export_accuracy_scorecard(
                call_records=[{
                    "callId": "fake_synth",
                    "mediaSha256": "a" * 64,
                    "labelProvenance": "independent_human_dual_blind",
                    "syntheticEngineeringOnly": True,
                }]
            )

    def test_redacted_scorecard_exports_metrics_and_blocks_private_leaks(self) -> None:
        # Register 3 holdout calls
        records = []
        for idx in range(1, 4):
            media = self.root / f"holdout_{idx}.mp4"
            media.write_bytes(f"holdout-media-{idx}".encode())
            sha = wf.sha256_file(media)
            wf.register_call_split(
                self.registry,
                call_id=f"call_h{idx}",
                media_sha256=sha,
                split="holdout",
                person_ids=[f"hp_{idx}a", f"hp_{idx}b"],
            )
            records.append({
                "callId": f"call_h{idx}",
                "mediaSha256": sha,
                "labelProvenance": "independent_human_dual_blind",
                "baselineVisual": {
                    "scores": [
                        {
                            "category": "blink", "status": "scored",
                            "referenceCount": 12, "predictions": 10, "matched": 8, "abstentions": 5,
                            "f1": 16 / 22,
                            "coverage": {"frames": 500, "availableFrames": 460, "calibratedSeconds": 20.0},
                        },
                        {
                            "category": "yawn", "status": "scored",
                            "referenceCount": 2, "predictions": 2, "matched": 1, "abstentions": 0,
                            "f1": 0.5,
                            "coverage": {"frames": 500, "availableFrames": 460, "calibratedSeconds": 20.0},
                        },
                    ],
                    "trackContinuity": {"overall": {"identitySwitches": 10, "comparableTransitions": 500, "identitySwitchRate": 0.02, "fragmentation": 8}},
                },
                "candidateVisual": {
                    "scores": [
                        {
                            "category": "blink", "status": "scored",
                            "referenceCount": 12, "predictions": 12, "matched": 12, "abstentions": 1,
                            "f1": 1.0,
                            "coverage": {"frames": 500, "availableFrames": 490, "calibratedSeconds": 20.0},
                        },
                        {
                            "category": "yawn", "status": "scored",
                            "referenceCount": 2, "predictions": 2, "matched": 2, "abstentions": 0,
                            "f1": 1.0,
                            "coverage": {"frames": 500, "availableFrames": 490, "calibratedSeconds": 20.0},
                        },
                    ],
                    "trackContinuity": {"overall": {"identitySwitches": 1, "comparableTransitions": 500, "identitySwitchRate": 0.002, "fragmentation": 1}},
                },
                "baselineVoice": {"before": {"referenceSeconds": 50.0, "missSeconds": 10.0, "falseAlarmSeconds": 2.0, "confusionSeconds": 8.0, "errorRate": 0.40}},
                "candidateVoice": {"before": {"referenceSeconds": 50.0, "missSeconds": 1.0, "falseAlarmSeconds": 0.5, "confusionSeconds": 1.0, "errorRate": 0.05}},
                "baselineCaptions": {"referenceWords": 100, "wordErrors": 20, "wordErrorRate": 0.20},
                "candidateCaptions": {"referenceWords": 100, "wordErrors": 3, "wordErrorRate": 0.03},
            })

        reg = wf.load_split_registry(self.registry)
        sc = wf.export_accuracy_scorecard(
            call_records=records,
            registry=reg,
            split_filter="holdout",
            forbidden_tokens=["/" + "Users/", "Alice", "transcript"],
        )
        self.assertTrue(sc["independentLabelsVerified"])
        self.assertEqual(sc["status"], "READY")
        self.assertIn("blink", sc["eventClasses"])
        # Exploratory yawn MUST NOT be pooled into supported eventClasses!
        self.assertNotIn("yawn", sc["eventClasses"])
        self.assertIn("yawn", sc["exploratoryClasses"])
        self.assertEqual(sc["eventClasses"]["blink"]["referenceCount"], 36)
        self.assertTrue(sc["eventClasses"]["blink"]["meetsMinDenominator"])
        self.assertAlmostEqual(sc["trackIdSwitchRate"]["candidate"], 0.002)
        self.assertAlmostEqual(sc["speakerDer"]["candidate"], 0.05)
        self.assertAlmostEqual(sc["captionWer"]["candidate"], 0.03)
        self.assertIsNotNone(sc["eventClasses"]["blink"]["uncertainty95"])

        # Verify pairedSessions use "callId" (never "id") and count-aggregated dicts (never scalar %).
        blink_pairs = sc["eventClasses"]["blink"]["pairedSessions"]
        self.assertEqual([p["callId"] for p in blink_pairs], ["call_h1", "call_h2", "call_h3"])
        for p in blink_pairs:
            self.assertNotIn("id", p)
            self.assertEqual(p["baseline"], {"tp": 8, "fp": 2, "fn": 4})
            self.assertEqual(p["candidate"], {"tp": 12, "fp": 0, "fn": 0})
        for gate_key, exp_b, exp_c in (
            ("trackIdSwitchRate", {"numerator": 10, "denominator": 500}, {"numerator": 1, "denominator": 500}),
            ("captionWer", {"numerator": 20, "denominator": 100}, {"numerator": 3, "denominator": 100}),
            ("speakerDer", {"numerator": 20.0, "denominator": 50.0}, {"numerator": 2.5, "denominator": 50.0}),
        ):
            pairs = sc[gate_key]["pairedSessions"]
            self.assertEqual([p["callId"] for p in pairs], ["call_h1", "call_h2", "call_h3"])
            for p in pairs:
                self.assertNotIn("id", p)
                self.assertEqual(p["baseline"], exp_b)
                self.assertEqual(p["candidate"], exp_c)

        # Duplicate callId MUST be rejected.
        with self.assertRaises(wf.WorkflowError):
            wf.export_accuracy_scorecard(call_records=[records[0], records[0]], registry=reg, split_filter="holdout")

        # Under-powered calls (< min_calls) or under-powered event count (< min_events_per_class)
        # MUST keep independentLabelsVerified=False and status=BLOCKED!
        few_calls = wf.export_accuracy_scorecard(call_records=records[:2], registry=reg, split_filter="holdout")
        self.assertFalse(few_calls["independentLabelsVerified"])
        self.assertEqual(few_calls["status"], "BLOCKED")
        self.assertTrue(any("insufficient_independent_calls" in b for b in few_calls["blockers"]))

        low_events = wf.export_accuracy_scorecard(
            call_records=records, registry=reg, split_filter="holdout", min_events_per_class=50
        )
        self.assertFalse(low_events["independentLabelsVerified"])
        self.assertEqual(low_events["status"], "BLOCKED")
        self.assertTrue(any("insufficient_events:blink" in b for b in low_events["blockers"]))

        # Redaction checks aligned with scorer.py reject private paths, transcripts, secrets & geometry keys!
        for bad_payload in (
            {"bad": "/" + "Users/someone/private/video.mp4"},
            {"bad": "/" + "home/alice/clip.mov"},
            {"bad": "/" + "private/var/folders/ab/tmp/clip.mov"},
            {"bad": "file:///" + "Users/someone/clip.mp4"},
            {"bad": "C:\\" + "Users\\bob\\clip.mp4"},
            {"bad": "00:00:01,000 --> 00:00:02,000"},
            {"bad": "WEBVTT\n\n00:00.000 --> 00:01.000"},
            {"bad": "Bearer " + "A" * 20},
            {"bad": "sk-" + "a1b2c3d4e5f6g7h8i9"},
            {"tile": {"x": 0}},
            {"raw_transcript": "hello world"},
            {"api_key": "secret-val"},
        ):
            with self.assertRaises(wf.WorkflowError, msg=f"Failed to reject {bad_payload!r}"):
                wf.assert_redacted_json(bad_payload)

        # Verify direct + subprocess end-to-end compatibility with mission scorer.py if present!
        scorer_path = Path(__file__).resolve().parents[3] / "scorer.py"
        if scorer_path.is_file():
            import subprocess
            sys.path.insert(0, str(scorer_path.parent))
            import scorer  # type: ignore

            area = scorer.score_accuracy(sc)
            self.assertEqual(area.status, "PASS", f"Expected scorer PASS, got {area}")
            # Under-powered scorecard MUST score BLOCKED in scorer.py!
            self.assertEqual(scorer.score_accuracy(few_calls).status, "BLOCKED")
            self.assertEqual(scorer.score_accuracy(low_events).status, "BLOCKED")
            # Duplicate callId guard in scorer.py MUST trigger FAIL when a callId is duplicated!
            dup_sc = json.loads(json.dumps(sc))
            dup_sc["eventClasses"]["blink"]["pairedSessions"][1]["callId"] = "call_h1"
            self.assertEqual(scorer.score_accuracy(dup_sc).status, "FAIL")

            # Run scorer.py CLI end-to-end on a temp-dir mission payload containing our exported accuracy scorecard!
            mission_doc = {
                "schemaVersion": 1,
                "revision": {"candidateBinarySha256": "a" * 64, "baselineBinarySha256": "b" * 64},
                "areas": {"accuracy": sc},
            }
            in_json = self.root / "scorer_in.json"
            out_json = self.root / "scorer_out.json"
            out_md = self.root / "scorer_out.md"
            in_json.write_text(json.dumps(mission_doc), encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, "-B", str(scorer_path), "--input", str(in_json),
                 "--json-out", str(out_json), "--md-out", str(out_md)],
                capture_output=True, text=True, check=False,
            )
            self.assertIn(proc.returncode, (0, 1, 2), proc.stderr)
            scored_doc = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(scored_doc["areas"]["accuracy"]["status"], "PASS")
            self.assertTrue(out_md.is_file())

    def test_cli_end_to_end_init_compare_adjudicate_and_blocked_export(self) -> None:
        work = self.root / "cli_work"
        out_dir = self.root / "cli_out"
        rc = wf.main([
            "init", "--media", str(self.media_a), "--out-dir", str(work),
            "--registry", str(self.registry), "--call-id", "call_cli_1",
            "--split", "dev", "--persons", "anon_p1", "anon_p2", "--duration", "12.0",
        ])
        self.assertEqual(rc, 0)
        ra_path = work / "call_cli_1_reviewer_a.json"
        rb_path = work / "call_cli_1_reviewer_b.json"
        ra = json.loads(ra_path.read_text(encoding="utf-8"))
        rb = json.loads(rb_path.read_text(encoding="utf-8"))
        ra["reviewerId"] = "rev_alpha"
        rb["reviewerId"] = "rev_beta"
        tile = {"x": 0.0, "y": 0.0, "width": 0.5, "height": 1.0}
        ra["events"] = [{"category": "blink", "start": 3.00, "tile": tile, "participant": "P1"}]
        rb["events"] = [{"category": "blink", "start": 3.04, "tile": tile, "participant": "P1"}]
        ra_path.write_text(json.dumps(ra), encoding="utf-8")
        rb_path.write_text(json.dumps(rb), encoding="utf-8")

        cmp_out = work / "agreement.json"
        self.assertEqual(wf.main([
            "compare", "--reviewer-a", str(ra_path), "--reviewer-b", str(rb_path),
            "--media", str(self.media_a), "--out", str(cmp_out),
        ]), 0)
        cmp_doc = json.loads(cmp_out.read_text(encoding="utf-8"))
        self.assertEqual(cmp_doc["conflictCount"], 0)

        dec_path = work / "decisions.json"
        dec_path.write_text(json.dumps({
            "labelProvenance": "independent_human_dual_blind",
            "blindedToTelemioOutput": True,
            "adjudicatorId": "adj_gamma",
            "resolutions": [],
        }), encoding="utf-8")
        self.assertEqual(wf.main([
            "adjudicate", "--reviewer-a", str(ra_path), "--reviewer-b", str(rb_path),
            "--decisions", str(dec_path), "--out-dir", str(out_dir), "--media", str(self.media_a),
        ]), 0)
        self.assertTrue((out_dir / "call_cli_1_visual_ref.json").is_file())

        # Empty callRecords exports BLOCKED scorecard
        inp = work / "scorecard_in.json"
        out_sc = work / "scorecard_out.json"
        inp.write_text(json.dumps({"callRecords": [], "syntheticChecks": []}), encoding="utf-8")
        self.assertEqual(wf.main(["export-scorecard", "--inputs", str(inp), "--out", str(out_sc)]), 0)
        sc_doc = json.loads(out_sc.read_text(encoding="utf-8"))
        self.assertEqual(sc_doc["status"], "BLOCKED")
        self.assertFalse(sc_doc["independentLabelsVerified"])


    def _blind_pair(self):
        paths = wf.init_blind_templates(media_path=self.media_a, out_dir=self.root / "review",
                                        call_id="call_A", split="dev", person_ids=["redacted_1"],
                                        registry_path=self.registry, duration_seconds=30.0,
                                        include_exploratory_yawn=True)
        a, b = [json.loads(path.read_text(encoding="utf-8")) for path in paths]
        for i, stream in enumerate((a, b)):
            stream["reviewerId"] = f"observer_{i}"
            stream["events"] = [{"category": "yawn", "start": 3.0, "peak": 4.0, "recovery": 5.0}]
            stream["wording"] = [{"turn": 0, "labels": ["frustrated"]}, {"turn": 1, "labels": []}]
            stream["links"] = [{"start": 2, "end": 3, "epoch": 0, "speaker": 1, "track": 2}]
            stream["shoulderWindows"] = [{"start": 0, "end": 24, "cycles": 5, "track": 2,
                                          "referenceTrace": [{"time": 1, "y": 0.5}]}]
        return a, b

    def test_dual_review_streams_and_private_reference_exports(self):
        a, b = self._blind_pair()
        b["wording"][0]["labels"] = ["curious"]
        b["links"][0]["speaker"] = 2
        b["shoulderWindows"][0]["cycles"] = 6
        report = wf.compare_reviewers(a, b)
        self.assertEqual(report["conflictCount"], 3)
        self.assertEqual(report["streamAgreement"]["wording"]["exactFraction"], 0.5)
        self.assertEqual(report["streamAgreement"]["links"]["exactFraction"], 0)
        decisions = {"labelProvenance": "independent_human_dual_blind",
                     "adjudicatorId": "observer_3", "blindedToTelemioOutput": True,
                     "resolutions": [{"conflictId": r["conflictId"], "action": "keep_b"}
                                     for r in report["conflicts"]]}
        with self.assertRaises(wf.WorkflowError):
            wf.adjudicate_annotations(a, b, dict(decisions, resolutions=decisions["resolutions"] * 2))
        with self.assertRaises(wf.WorkflowError):
            wf.adjudicate_annotations(a, b, dict(decisions, adjudicatorId="observer_0"))
        bundle = wf.adjudicate_annotations(a, b, decisions)
        self.assertEqual(bundle["wordingReference"]["wording"], b["wording"])
        self.assertEqual(bundle["linksReference"]["links"], b["links"])
        self.assertEqual(bundle["visualReference"]["shoulderWindows"], b["shoulderWindows"])
        self.assertEqual(bundle["visualReference"]["events"][0]["peak"], 4.0)
        self.assertNotIn("observer_", json.dumps(bundle))
        out = self.root / "export"
        argv = ["adjudicate", "--out-dir", str(out)]
        for name, value in (("reviewer-a", a), ("reviewer-b", b), ("decisions", decisions)):
            path = self.root / (name + ".json")
            path.write_text(json.dumps(value), encoding="utf-8")
            argv += ["--" + name, str(path)]
        self.assertEqual(wf.main(argv), 0)
        for key in ("links", "wording"):
            doc = json.loads((out / ("call_A_" + key + "_ref.json")).read_text(encoding="utf-8"))
            self.assertEqual(doc[key], b[key])
            self.assertNotIn("mediaSha256", doc)

    def test_duplicate_windows_missing_inputs_and_cuts(self):
        a, b = self._blind_pair()
        for key in ("wording", "links", "shoulderWindows", "events"):
            with self.assertRaises(wf.WorkflowError):
                wf.compare_reviewers(dict(a, **{key: a[key] * 2}), b)
        bad = dict(a["shoulderWindows"][0], referenceTrace=[{"time": 1, "y": 0.2}, {"time": 1, "y": 0.1}])
        with self.assertRaises(wf.WorkflowError):
            wf.compare_reviewers(dict(a, shoulderWindows=[bad]), b)
        b["links"][0]["epoch"] = 1
        self.assertEqual(wf.compare_reviewers(a, b)["conflictCount"], 1)
        empty = wf.compare_reviewers(dict(a, wording=[]), dict(b, wording=[]))
        self.assertIsNone(empty["streamAgreement"]["wording"]["exactFraction"])
        self.assertEqual(wf.export_accuracy_scorecard(call_records=[])["status"], "BLOCKED")

    def test_registry_rejects_cross_call_or_person_leakage_and_tampering(self):
        self._blind_pair()
        with self.assertRaises(wf.WorkflowError):
            wf.register_call_split(self.registry, call_id="call_B", split="train",
                                   media_sha256=wf.sha256_file(self.media_b), person_ids=["redacted_1"])
        reg = wf.load_split_registry(self.registry)
        reg["personSplits"] = {}
        with self.assertRaises(wf.WorkflowError):
            wf.assert_registry_disjoint(reg)
        call = {"callId": "call_A", "mediaSha256": wf.sha256_file(self.media_a),
                "labelProvenance": "independent_human_dual_blind"}
        with self.assertRaises(wf.WorkflowError):
            wf.export_accuracy_scorecard(call_records=[call, dict(call, callId="call_B")])


if __name__ == "__main__":
    unittest.main()
