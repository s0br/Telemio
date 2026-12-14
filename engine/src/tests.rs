use super::*;

fn face(x: f64) -> Detection {
    Detection {
        x,
        y: 0.3,
        width: 0.12,
        height: 0.18,
        quality: 0.9,
        brow: 0.2,
        eye: 0.1,
        mouth: 0.0,
    }
}

impl Engine {
    fn frame<const N: usize>(&mut self, seconds: f64, input: [Detection; N]) -> [Sample; N] {
        let mut out = [Sample::default(); N];
        assert!(self.process(seconds, &input, &mut out));
        out
    }
    fn calibrated() -> Self {
        let mut e = Self::default();
        for f in 0..=12 {
            let [out] = e.frame(f as f64 / 10., [face(0.1)]);
            assert_eq!(out.eye.percent.is_finite(), f == 12);
        }
        e
    }
}

#[test]
fn cut_forgets_baselines_but_keeps_clock_and_counter() {
    let mut e = Engine::calibrated();
    e.frame(
        1.3,
        [Detection {
            eye: 0.01,
            ..face(0.1)
        }],
    );
    unsafe { telemio_reset_tracks(&mut e) };
    assert!(!e.process(1.2, &[], &mut []));
    let [first, second] = e.frame(1.4, [face(0.1), face(0.7)]);
    assert_eq!((first.id, second.id), (2, 3));
    assert!(first.eye.percent.is_nan() && first.eye.onset.is_nan());
}

#[test]
fn five_tracks_reorder_without_mixing_baselines() {
    let mut e = Engine::default();
    let mut input: [_; 5] = std::array::from_fn(|i| {
        let x = 0.03 + 0.19 * i as f64;
        Detection {
            brow: 0.1 + x,
            ..face(x)
        }
    });
    let mut ids = [1, 2, 3, 4, 5];
    for f in 0..60 {
        let out = e.frame(f as f64 / 30., input);
        assert_eq!(out.map(|v| v.id), ids);
        if f > 37 {
            assert!(out.iter().all(|v| v.brow.percent.abs() < 1e-6));
        }
        input.rotate_left(2);
        ids.rotate_left(2);
    }
    input[2].brow *= 1.2;
    let out = e.frame(2., input);
    assert!((out[2].brow.percent - 20.).abs() < 1e-6);
    assert_eq!(out[2].id, ids[2]);
}

#[test]
fn velocity_predicts_crossing() {
    let mut e = Engine::default();
    for f in 0..=16 {
        let offset = f as f64 * 0.025;
        let mut input = [face(0.2 + offset), face(0.61 - offset)];
        input.sort_by(|a, b| a.x.total_cmp(&b.x));
        let out = e.frame(f as f64 / 20., input);
        assert_eq!(out.map(|s| s.id), if f <= 8 { [1, 2] } else { [2, 1] });
    }
}

#[test]
fn occlusion_does_not_let_a_missing_prediction_steal_the_visible_neighbor() {
    // The moving face disappears just before passing the second face.
    // A few pixels of detector jitter must not hand the second face's
    // measurements to an extrapolated box on the other trajectory.
    for reversed in [false, true] {
        let mut engine = Engine::default();
        let seated = |x| Detection {
            brow: 0.35,
            ..face(x)
        };
        for i in 0..=39 {
            let x = 0.12 + (i as f64 - 32.).max(0.) / 25.;
            let mut pair = [face(x), seated(0.514)];
            if reversed && i % 2 == 1 {
                pair.reverse();
            }
            engine.frame(i as f64 / 25., pair);
        }
        for i in 40..=42 {
            let x = if i == 42 { 0.518 } else { 0.514 };
            let time = i as f64 / 25.;
            let visible = if reversed && i == 42 {
                // An unrelated entrant must not change the local assignment.
                let [new, visible] = engine.frame(time, [face(0.85), seated(x)]);
                assert_eq!(new.id, 3);
                visible
            } else {
                engine.frame(time, [seated(x)])[0]
            };
            assert_eq!(visible.id, 2, "visible track stolen at frame {i}");
            assert!(visible.brow.percent.abs() < 1e-6);
        }
        let mut pair = [face(0.56), seated(0.514)];
        if reversed {
            pair.reverse();
        }
        let mut result = engine.frame(43. / 25., pair);
        if reversed {
            result.reverse();
        }
        assert_eq!(result.map(|s| s.id), [1, 2]);
        assert!(result.iter().all(|s| s.brow.percent.abs() < 1e-6));
    }
}

#[test]
fn short_occlusion_after_fast_motion_recovers_a_stopped_face() {
    let mut engine = Engine::default();
    for i in 0..=7 {
        let t = i as f64 / 25.;
        assert_eq!(engine.frame(t, [face(0.10 + t)])[0].id, 1);
    }
    for i in 8..=10 {
        engine.frame(i as f64 / 25., []);
    }
    // 160 ms after the last sighting, extrapolation overshoots by > 1 box.
    // The face has actually stopped where it was last observed.
    assert_eq!(engine.frame(0.44, [face(0.38)])[0].id, 1);
    assert_eq!(engine.frame(0.48, [face(0.38)])[0].id, 1);
    // An entrance outside either plausible position still needs a new ID.
    engine.frame(0.52, []);
    assert_eq!(engine.frame(0.56, [face(0.88)])[0].id, 2);
}

#[test]
fn extended_missing_interval_requires_fresh_measurements_before_cues() {
    let mut engine = Engine::calibrated();
    engine.frame(1.40, []);
    let different = Detection {
        brow: 0.4,
        ..face(0.1)
    };
    // The geometric track may be retained for up to RETENTION. Its measurement
    // baseline must expire at MAX_GAP, just as it does in the Swift analyzer.
    for i in 0..=12 {
        let [s] = engine.frame(1.70 + i as f64 / 10., [different]);
        assert_eq!(s.id, 1);
        assert!(s.brow.onset.is_nan());
        if i < 12 {
            assert!(s.brow.percent.is_nan());
        } else {
            assert!(s.brow.percent.abs() < 1e-6);
        }
    }
}

#[test]
fn short_dropout_keeps_id_but_cannot_confirm_an_event() {
    let mut e = Engine::calibrated();
    let raised = Detection {
        brow: 0.25,
        ..face(0.1)
    };
    e.frame(1.3, [raised]);
    e.frame(1.4, []);
    let [out] = e.frame(1.6, [raised]);
    assert_eq!(out.id, 1);
    assert!(out.brow.onset.is_nan());
    assert!((out.brow.percent - 25.).abs() < 1e-6);
    let [out] = e.frame(2.5, [raised]);
    assert_eq!(out.id, 2);
    assert!(out.brow.percent.is_nan());
}

#[test]
fn jitter_and_calibration_outlier_are_robust() {
    let mut e = Engine::default();
    for f in 0..300 {
        let jitter = (f % 3) as f64 - 1.;
        let mut d = face(0.2 + jitter * 0.003);
        d.eye = if f == 7 { 0.0 } else { 0.1 + jitter * 0.003 };
        let [out] = e.frame(f as f64 / 30., [d]);
        assert_eq!(out.id, 1);
        assert!(out.eye.onset.is_nan());
        if f >= 40 {
            assert!(out.eye.percent.abs() < 4.);
        }
    }
}

#[test]
fn event_is_time_based_latched_and_signed() {
    for fps in [5, 15, 60, 120] {
        let mut e = Engine::calibrated();
        let mut events = Vec::new();
        for i in 0..fps * 4 {
            let time = 1.4 + i as f64 / fps as f64;
            let mut d = face(0.1);
            d.eye = if time < 2.0 {
                0.055
            } else if time < 3.0 {
                0.086
            } else if time < 3.8 {
                0.1
            } else {
                0.13
            };
            let [out] = e.frame(time, [d]);
            if out.eye.onset.is_finite() {
                let duration = time - out.eye.onset;
                assert!((CONFIRM..=CONFIRM + 1. / fps as f64 + 1e-6).contains(&duration));
                events.push(out.eye.peak.round() as i32);
            }
        }
        assert_eq!(events, [-45, 30]);
    }
}

#[test]
fn invalid_inputs_do_not_corrupt_track_or_clock() {
    let mut e = Engine::calibrated();
    for t in [f64::NAN, f64::INFINITY, -1., 1.2, 1.1] {
        assert!(!e.process(t, &[], &mut []));
    }
    let [bad, valid] = e.frame(
        1.3,
        [
            face(f64::NAN),
            Detection {
                eye: f64::INFINITY,
                mouth: -0.01,
                ..face(0.1)
            },
        ],
    );
    assert_eq!(bad.id, 0);
    assert_eq!(valid.id, 1);
    assert!(valid.brow.percent.is_finite());
    assert!(valid.eye.percent.is_nan());
    assert!(valid.mouth.percent.is_nan());
    for (i, quality) in [0.2, f64::NAN].into_iter().enumerate() {
        let [out] = e.frame(
            1.4 + i as f64 / 10.,
            [Detection {
                quality,
                ..face(0.1)
            }],
        );
        assert!(out.brow.percent.is_nan());
    }
    let [out] = e.frame(
        1.7,
        [Detection {
            mouth: 0.02,
            ..face(0.1)
        }],
    );
    assert!((out.mouth.percent - 20.).abs() < 1e-6);
}

#[test]
fn track_memory_is_bounded_during_churn() {
    let mut e = Engine::default();
    for f in 0..15 {
        let out = e.frame(f as f64 / 30., [face((f % 5) as f64 * 0.2); MAX_FACES]);
        let mut ids = out.map(|s| s.id);
        ids.sort_unstable();
        assert!(ids.windows(2).all(|pair| pair[0] < pair[1]));
        assert!(e.tracks.len() <= MAX_TRACKS);
    }
}

fn sustained(engine: &Engine, id: u64) -> Option<Reading> {
    let mut reading = Reading::default();
    unsafe { telemio_sustained_opening(engine, id, &mut reading) }.then_some(reading)
}

#[test]
fn opening_waits_for_contiguous_evidence_then_latches_until_recovery() {
    let mut e = Engine::calibrated();
    let open = Detection {
        mouth: 0.21,
        ..face(0.1)
    };
    for i in 13..=71 {
        let detection = match i {
            19 | 41 => Detection {
                quality: 0.53,
                ..open
            },
            27 => Detection {
                mouth: 0.28,
                ..open
            },
            38 => Detection {
                mouth: 0.14,
                ..open
            },
            51 => face(0.1),
            _ => open,
        };
        e.frame(i as f64 / 10., [detection]);
        let event = sustained(&e, 1);
        if i == 32 {
            let reading = event.unwrap();
            assert_eq!(reading.onset, 2.);
            assert!((reading.peak - 280.).abs() < 1e-6);
        } else if i == 64 {
            assert_eq!(event.unwrap().onset, 5.2);
        } else {
            assert!(event.is_none(), "unexpected confirmation at {i}");
        }
    }
}

#[test]
fn missing_faces_cuts_and_timestamp_gaps_break_unconfirmed_hold() {
    let mut e = Engine::calibrated();
    let open = Detection {
        mouth: 0.21,
        ..face(0.1)
    };
    for i in 13..=58 {
        let t = i as f64 / 10.;
        match i {
            22 => {
                e.frame(t, []);
            }
            31..=33 => continue,
            44 => {
                unsafe { telemio_reset_tracks(&mut e) };
            }
            _ => {
                e.frame(t, [open]);
            }
        }
        assert!(sustained(&e, 1).is_none());
        assert!(sustained(&e, 2).is_none());
    }
}

#[test]
fn sustained_opening_rejects_high_baseline_and_small_opening() {
    let mut e = Engine::default();
    for i in 0..=40 {
        let a = Detection {
            mouth: if i < 14 { 0. } else { 0.11 },
            ..face(0.1)
        };
        let b = Detection {
            mouth: if i < 14 { 0.2 } else { 0.25 },
            ..face(0.7)
        };
        e.frame(i as f64 / 10., [a, b]);
        assert!(sustained(&e, 1).is_none() && sustained(&e, 2).is_none());
    }
}

#[test]
fn retiring_a_tile_preserves_pending_neighbor_and_clock() {
    let mut engine = Engine::default();
    for f in 0..=12 {
        engine.frame(f as f64 / 10., [face(0.1), face(0.7)]);
    }
    let pair = [0.7, 0.1].map(|x| Detection {
        brow: 0.3,
        ..face(x)
    });
    engine.frame(1.3, pair);
    unsafe {
        telemio_retire_track(&mut engine, 1);
        telemio_retire_track(&mut engine, 1);
        telemio_retire_track(&mut engine, 999);
    }
    assert!(!engine.process(1.3, &[], &mut []));
    let [stable, fresh] = engine.frame(1.4, pair);
    assert_eq!((stable.id, fresh.id), (2, 3));
    assert_eq!(stable.brow.onset, 1.3);
    assert!(fresh.brow.percent.is_nan() && fresh.brow.onset.is_nan());
}

#[test]
fn timing_extension_preserves_original_abi_and_is_only_visible_on_confirmation() {
    use std::mem::size_of;
    assert_eq!(size_of::<Reading>(), 24);
    assert_eq!(size_of::<Sample>(), 80);
    assert_eq!(size_of::<EventTiming>(), 32);
    let mut engine = Engine::calibrated();
    let mut timing = EventTiming::default();
    let moved = Detection {
        brow: 0.24,
        mouth: 0.24,
        ..face(0.1)
    };
    engine.frame(1.3, [moved]);
    unsafe {
        assert!(!telemio_event_timing(&engine, 1, 0, &mut timing));
        engine.frame(
            1.33,
            [Detection {
                brow: 0.29,
                mouth: 0.3,
                ..moved
            }],
        );
        let [sample] = engine.frame(1.37, [moved]);
        assert!(telemio_event_timing(&engine, 1, 0, &mut timing));
        assert_eq!(
            (timing.onset, timing.peak_time, timing.confirmation),
            (1.3, 1.33, 1.37)
        );
        assert_eq!(timing.peak, sample.brow.peak);
        assert!(!telemio_event_timing(&engine, 1, 8, &mut timing));
        assert!(!telemio_event_timing(&engine, 2, 0, &mut timing));
        assert!(!telemio_event_timing(&engine, 1, 3, &mut timing));
        for i in 14..=25 {
            engine.frame(i as f64 / 10., [moved]);
        }
        assert!(!telemio_event_timing(&engine, 1, 0, &mut timing));
        assert!(telemio_event_timing(&engine, 1, 3, &mut timing));
        assert_eq!(
            (timing.onset, timing.peak_time, timing.confirmation),
            (1.3, 1.33, 2.5)
        );
        telemio_reset_tracks(&mut engine);
        assert!(!telemio_event_timing(&engine, 1, 3, &mut timing));
    }
}

#[test]
fn tracking_resists_partial_occlusion_shrink_reentry_and_fast_entry_crossing() {
    // Scenario 1: Partial occlusion shrinks detected box while quality drops, then full face recovers.
    {
        let mut e = Engine::default();
        for f in 0..30 {
            let t = f as f64 / 25.;
            let d = match f {
                12 => Detection { x: 0.215, y: 0.31, width: 0.09, height: 0.15, quality: 0.35, ..face(0.20) },
                13 => Detection { x: 0.225, y: 0.32, width: 0.07, height: 0.12, quality: 0.30, ..face(0.20) },
                14 => Detection { x: 0.232, y: 0.33, width: 0.052, height: 0.10, quality: 0.28, ..face(0.20) },
                15 => Detection { x: 0.228, y: 0.325, width: 0.055, height: 0.105, quality: 0.30, ..face(0.20) },
                _ => face(0.20),
            };
            let [out] = e.frame(t, [d]);
            assert_eq!(out.id, 1, "partial occlusion frame {f} switched ID");
        }
    }

    // Scenario 2: Lean right, brief 0.45s occlusion, return to original tile seat.
    {
        let mut e = Engine::default();
        for f in 0..8 {
            let t = f as f64 / 25.;
            let [out] = e.frame(t, [face(0.20 + f as f64 * 0.016)]);
            assert_eq!(out.id, 1);
        }
        for f in 8..19 {
            e.frame(f as f64 / 25., []);
        }
        let [out] = e.frame(19. / 25., [face(0.28)]);
        assert_eq!(out.id, 1, "return-to-seat after occlusion switched ID");
    }

    // Scenario 3: Occlusion 0.48s with 0.95*w shift and moderate scale change inside gate.
    {
        let mut e = Engine::default();
        for f in 0..5 {
            assert_eq!(e.frame(f as f64 / 25., [face(0.30)])[0].id, 1);
        }
        for f in 5..17 {
            e.frame(f as f64 / 25., []);
        }
        let shifted = Detection {
            x: 0.30 + 0.95 * 0.12,
            width: 0.12 * 1.24,
            height: 0.18 * 1.24,
            ..face(0.30)
        };
        assert_eq!(e.frame(17. / 25., [shifted])[0].id, 1);
        // A face far outside the search gate must still spawn a new track ID.
        let [far] = e.frame(18. / 25., [face(0.82)]);
        assert_eq!(far.id, 2);
    }

    // Scenario 4: Moving face occluded 0.36s at v = +0.75/s continues trajectory.
    {
        let mut e = Engine::default();
        for f in 0..8 {
            let t = f as f64 / 25.;
            assert_eq!(e.frame(t, [face(0.10 + 0.75 * t)])[0].id, 1);
        }
        for f in 8..17 {
            e.frame(f as f64 / 25., []);
        }
        let t = 17. / 25.;
        assert_eq!(e.frame(t, [face(0.10 + 0.75 * t)])[0].id, 1);
    }

    // Scenario 5: Fast entry crossing after only 3 frames.
    {
        let mut e = Engine::default();
        for f in 0..10 {
            let t = f as f64 / 25.;
            let xa = 0.25 + 0.65 * t;
            let xb = 0.45 - 0.65 * t;
            let mut input = [face(xa), face(xb)];
            let swapped = xa > xb;
            if swapped {
                input.swap(0, 1);
            }
            let out = e.frame(t, input);
            let expected = if swapped { [2, 1] } else { [1, 2] };
            assert_eq!(out.map(|s| s.id), expected, "fast crossing frame {f}");
        }
    }
}

#[test]
fn gradual_sustained_opening_backtracks_ramp_without_false_positives() {
    // Gradual 120ms opening ramp starting at t=2.00 confirms with onset=2.00.
    {
        let mut e = Engine::calibrated();
        let mut onset: Option<f64> = None;
        for step in 0..70 {
            let t = 1.40 + step as f64 / 25.;
            let mouth = if t < 2.00 - 1e-9 || t >= 3.28 - 1e-9 {
                0.01
            } else if t < 2.04 - 1e-9 {
                0.13
            } else if t < 2.08 - 1e-9 {
                0.145
            } else if t < 2.12 - 1e-9 {
                0.155
            } else {
                0.22
            };
            e.frame(t, [Detection { mouth, ..face(0.1) }]);
            if let Some(r) = sustained(&e, 1) {
                onset = Some(r.onset);
            }
        }
        assert!((onset.expect("expected gradual opening") - 2.0).abs() < 1e-6);
    }

    // Negative control 1: lingering at 0.13 (below 0.16) for 2s never confirms.
    {
        let mut e = Engine::calibrated();
        for step in 0..70 {
            let t = 1.40 + step as f64 / 25.;
            e.frame(t, [Detection { mouth: 0.135, ..face(0.1) }]);
            assert!(sustained(&e, 1).is_none());
        }
    }

    // Negative control 2: stale 0.60s linger at 0.13 before a short 0.90s wide opening
    // expires (>0.35s ramp cap) and must not falsely confirm.
    {
        let mut e = Engine::calibrated();
        for step in 0..70 {
            let t = 1.40 + step as f64 / 25.;
            let mouth = if t < 2.00 {
                0.01
            } else if t < 2.60 {
                0.135
            } else if t < 3.50 {
                0.22
            } else {
                0.01
            };
            e.frame(t, [Detection { mouth, ..face(0.1) }]);
            assert!(sustained(&e, 1).is_none(), "stale ramp confirmed at {t}");
        }
    }

    // Negative control 3: low-quality dip during ramp clears ramp_onset.
    {
        let mut e = Engine::calibrated();
        for step in 0..70 {
            let t = 1.40 + step as f64 / 25.;
            let (mouth, quality) = if t < 2.00 || t >= 3.24 {
                (0.01, 0.9)
            } else if t < 2.08 {
                (0.14, 0.9)
            } else if t < 2.12 {
                (0.15, 0.53)
            } else {
                (0.22, 0.9)
            };
            e.frame(t, [Detection { mouth, quality, ..face(0.1) }]);
            assert!(sustained(&e, 1).is_none(), "quality-broken ramp confirmed at {t}");
        }
    }
}
