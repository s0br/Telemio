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
