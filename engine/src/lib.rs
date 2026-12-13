//! Serial, per-source motion estimator. All time constants are in video seconds.
use std::slice;

mod assignment;
mod shoulder;
#[cfg(test)]
mod tests;
mod voice;

const MAX_FACES: usize = 32;
const MAX_TRACKS: usize = 2 * MAX_FACES;
const RETENTION: f64 = 0.85;
const MAX_GAP: f64 = 0.4;
const WARMUP: f64 = 1.15;
// Three observations at 30 Hz span 66.7 ms. Require temporal support even
// for brief movements and keep a single-frame compression glitch silent.
const CONFIRM: f64 = 0.06;
const BASELINE_SECONDS: f64 = 20.;
const COOLDOWN: f64 = 0.45;
const OPENING_HOLD: f64 = 1.2;
const OPENING_MAX_GAP: f64 = 0.25;

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Detection {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    quality: f64,
    brow: f64,
    eye: f64,
    mouth: f64,
}

impl Detection {
    fn valid_box(self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.width > 0.
            && self.width <= 1.
            && self.height > 0.
            && self.height <= 1.
            && self.x < 1.
            && self.y < 1.
            && self.x + self.width > 0.
            && self.y + self.height > 0.
    }

    fn center(self) -> (f64, f64) {
        (self.x + self.width * 0.5, self.y + self.height * 0.5)
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Reading {
    percent: f64,
    onset: f64,
    peak: f64,
}

impl Default for Reading {
    fn default() -> Self {
        Self {
            percent: f64::NAN,
            onset: f64::NAN,
            peak: f64::NAN,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Sample {
    id: u64,
    brow: Reading,
    eye: Reading,
    mouth: Reading,
}

#[derive(Default)]
struct Excursion {
    onset: f64,
    peak: f64,
    emitted: bool,
}

#[derive(Default)]
struct Channel {
    // At most 40 observations/s during calibration, then constant memory.
    calibration: Vec<f64>,
    started: f64,
    last_taken: f64,
    last_good: f64,
    baseline: Option<f64>,
    threshold: f64,
    excursion: Option<Excursion>,
    next_event: f64,
}

fn median(values: &mut [f64]) -> f64 {
    values.sort_unstable_by(f64::total_cmp);
    let mid = values.len() / 2;
    values[mid] * 0.5 + values[(values.len() - 1) / 2] * 0.5
}

impl Channel {
    fn observe(&mut self, time: f64, value: f64, floor: f64, threshold: f64) -> Reading {
        let mut out = Reading::default();
        let gap = time - self.last_good;
        if !value.is_finite() || value < 0. {
            self.cancel_unconfirmed();
            return out;
        }
        self.last_good = time;
        if gap > MAX_GAP {
            self.cancel_unconfirmed();
            self.calibration.clear();
        }
        if self.baseline.is_none() {
            if self.calibration.is_empty() {
                self.started = time;
            } else if time - self.last_taken < 0.025 {
                return out;
            }
            self.last_taken = time;
            self.calibration.push(value);
            if time - self.started < WARMUP || self.calibration.len() < 5 {
                return out;
            }
            // A blink or a few bad landmarks should not move the neutral value.
            let base = median(&mut self.calibration);
            for v in &mut self.calibration {
                *v = (*v - base).abs();
            }
            let mad = median(&mut self.calibration);
            self.threshold = threshold.max(400. * mad / base.max(floor));
            self.baseline = Some(base);
            self.calibration = Vec::new();
        }
        let base = self.baseline.unwrap();
        // The mouth gap often starts at zero. Use a fixed minimum reference
        // distance so tiny landmark errors cannot cause enormous relative changes.
        let delta = (value - base) / base.max(floor) * 100.;
        if !delta.is_finite() {
            self.cancel_unconfirmed();
            return out;
        }
        out.percent = delta;

        if let Some(active) = &self.excursion {
            if delta.signum() != active.peak.signum() || delta.abs() < 0.55 * self.threshold {
                self.excursion = None;
            }
        }
        if self.excursion.is_none() && delta.abs() >= self.threshold && time >= self.next_event {
            self.excursion = Some(Excursion {
                onset: time,
                peak: delta,
                emitted: false,
            });
        }
        if let Some(active) = &mut self.excursion {
            if delta.abs() > active.peak.abs() {
                active.peak = delta;
            }
            if !active.emitted && time - active.onset >= CONFIRM {
                out.onset = active.onset;
                out.peak = active.peak;
                active.emitted = true;
                self.next_event = time + COOLDOWN;
            }
        }
        // Let small, persistent changes in framing settle slowly. Freeze for
        // conspicuous movements, dropouts, and the post-event refractory time.
        // The reading above always uses the baseline *before* this observation.
        if self.excursion.is_none()
            && time >= self.next_event
            && gap <= MAX_GAP
            && delta.abs() < threshold * 0.5
        {
            let alpha = -(-gap / BASELINE_SECONDS).exp_m1();
            self.baseline = Some(base + alpha * (value - base));
        }
        out
    }

    fn cancel_unconfirmed(&mut self) {
        if self.excursion.as_ref().is_some_and(|e| !e.emitted) {
            self.excursion = None;
        }
    }
}

// Sustained changes are separate from the brief mouth movement channel. A
// confirmed bout stays latched across a dropout until we see recovery.
#[derive(Default)]
struct Opening {
    active: Option<Excursion>,
    event: Option<Reading>,
}

impl Opening {
    fn missing(&mut self) {
        self.event = None;
        if self.active.as_ref().is_some_and(|x| !x.emitted) {
            self.active = None;
        }
    }

    fn observe(&mut self, time: f64, gap: f64, face: Detection, delta: f64, noise: f64) {
        self.event = None;
        if !delta.is_finite() || face.quality < 0.6 || face.mouth > 1. {
            self.missing();
            return;
        }
        if gap > OPENING_MAX_GAP {
            self.missing();
        }
        // The mean inner lip aperture is in units of interocular distance.
        // Require both an absolute opening and a change from this track's
        // own baseline. These engineering thresholds are not a yawn label.
        let threshold = noise.max(80.);
        if face.mouth < 0.12 || delta < 0.7 * threshold {
            self.active = None;
        } else if self.active.is_none() && face.mouth >= 0.16 && delta >= threshold {
            self.active = Some(Excursion {
                onset: time,
                peak: delta,
                emitted: false,
            });
        }
        if let Some(active) = &mut self.active {
            active.peak = active.peak.max(delta);
            if !active.emitted && time >= active.onset + OPENING_HOLD {
                active.emitted = true;
                self.event = Some(Reading {
                    percent: delta,
                    onset: active.onset,
                    peak: active.peak,
                });
            }
        }
    }
}

struct Track {
    id: u64,
    bounds: Detection,
    seen: f64,
    velocity: (f64, f64),
    channels: [Channel; 3],
    opening: Opening,
}

impl Track {
    fn observe(&mut self, time: f64, d: Detection) -> Sample {
        let dt = time - self.seen;
        if dt > MAX_GAP {
            self.velocity = (0., 0.);
        } else if dt >= 0.005 {
            let (x, y) = self.bounds.center();
            let (nx, ny) = d.center();
            // Smooth velocity estimates and limit extrapolation after a dropout.
            let alpha = dt / (0.065 + dt);
            self.velocity.0 += alpha * ((nx - x) / dt - self.velocity.0);
            self.velocity.1 += alpha * ((ny - y) / dt - self.velocity.1);
        }
        self.bounds = d;
        self.seen = time;
        let good = (0.5..=1.).contains(&d.quality);
        let valid = |v| if good { v } else { f64::NAN };
        let mouth = self.channels[2].observe(time, valid(d.mouth), 0.10, 22.);
        self.opening
            .observe(time, dt, d, mouth.percent, self.channels[2].threshold);
        Sample {
            id: self.id,
            brow: self.channels[0].observe(time, valid(d.brow), 0.05, 10.),
            eye: self.channels[1].observe(time, valid(d.eye), 0.04, 18.),
            mouth,
        }
    }
}

#[derive(Default)]
pub struct Engine {
    tracks: Vec<Track>,
    last_time: Option<f64>,
    next_id: u64,
}

impl Engine {
    fn process(&mut self, time: f64, input: &[Detection], output: &mut [Sample]) -> bool {
        if !time.is_finite() || time < 0. || self.last_time.is_some_and(|last| time <= last) {
            return false;
        }
        self.last_time = Some(time);
        self.tracks.retain(|t| time - t.seen <= RETENTION);
        let matches = assignment::match_boxes(&self.tracks, input, time);
        for (i, &d) in input.iter().enumerate() {
            if !d.valid_box() {
                output[i] = Sample::default();
                continue;
            }
            let track = if matches[i] == usize::MAX {
                self.next_id += 1;
                self.tracks.push(Track {
                    id: self.next_id,
                    bounds: d,
                    seen: time,
                    velocity: (0., 0.),
                    channels: Default::default(),
                    opening: Opening::default(),
                });
                self.tracks.last_mut().unwrap()
            } else {
                &mut self.tracks[matches[i]]
            };
            output[i] = track.observe(time, d);
        }
        // Never use missing frames to confirm a fleeting movement.
        for t in self.tracks.iter_mut().filter(|t| t.seen != time) {
            t.opening.missing();
            for c in &mut t.channels {
                c.cancel_unconfirmed();
            }
        }
        if self.tracks.len() > MAX_TRACKS {
            self.tracks
                .sort_unstable_by(|a, b| b.seen.total_cmp(&a.seen));
            self.tracks.truncate(MAX_TRACKS);
        }
        true
    }
}

/// Query the confirmation in the latest processed frame without enlarging the
/// original C sample struct. No lookahead is used.
///
/// # Safety
/// Provide a live, serially owned handle and a distinct writable reading.
#[no_mangle]
pub unsafe extern "C" fn telemio_sustained_opening(
    engine: *const Engine,
    id: u64,
    output: *mut Reading,
) -> bool {
    let (Some(engine), Some(output)) = (engine.as_ref(), output.as_mut()) else {
        return false;
    };
    let Some(event) = engine
        .tracks
        .iter()
        .find(|t| t.id == id)
        .and_then(|t| t.opening.event)
    else {
        return false;
    };
    *output = event;
    true
}

#[no_mangle]
pub extern "C" fn telemio_create() -> *mut Engine {
    Box::into_raw(Box::new(Engine::default()))
}

/// # Safety
/// Pass only a live handle from telemio_create, once, with no concurrent calls.
#[no_mangle]
pub unsafe extern "C" fn telemio_destroy(engine: *mut Engine) {
    if !engine.is_null() {
        drop(Box::from_raw(engine));
    }
}

/// Discard all motion history after a scene cut, keeping source IDs and time monotonic.
///
/// # Safety
/// The caller exclusively owns the live handle for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn telemio_reset_tracks(engine: *mut Engine) {
    if let Some(engine) = engine.as_mut() {
        engine.tracks.clear();
    }
}

/// # Safety
/// The handle is exclusively owned during this call. Input and output point to
/// distinct initialized arrays of count elements, or may be null if count is zero.
#[no_mangle]
pub unsafe extern "C" fn telemio_process(
    engine: *mut Engine,
    time: f64,
    input: *const Detection,
    count: usize,
    output: *mut Sample,
) -> bool {
    let Some(engine) = engine.as_mut() else {
        return false;
    };
    if count == 0 {
        return engine.process(time, &[], &mut []);
    }
    if count > MAX_FACES || input.is_null() || output.is_null() {
        return false;
    }
    engine.process(
        time,
        slice::from_raw_parts(input, count),
        slice::from_raw_parts_mut(output, count),
    )
}

#[cfg(test)]
mod kinematics_tests {
    use super::*;

    fn calibrated() -> Channel {
        let mut c = Channel::default();
        for i in 0..=12 {
            c.observe(i as f64 * 0.1, 0.2, 0.05, 10.);
        }
        c
    }

    #[test]
    fn neutral_drift_adapts_but_a_held_change_does_not() {
        for rate in [10, 30, 60] {
            let mut c = calibrated();
            for i in 1..=rate * 20 {
                c.observe(1.2 + i as f64 / rate as f64, 0.208, 0.05, 10.);
            }
            let base = c.baseline.unwrap();
            assert!((base - (0.208 - 0.008 / std::f64::consts::E)).abs() < 1e-9);
            for i in 1..=rate * 20 {
                c.observe(21.2 + i as f64 / rate as f64, 0.28, 0.05, 10.);
            }
            assert_eq!(c.baseline, Some(base));
        }
    }

    #[test]
    fn three_frames_at_thirty_hz_confirm_a_short_change() {
        let mut c = calibrated();
        for i in 0..=2 {
            let r = c.observe(1.3 + i as f64 / 30., 0.25, 0.05, 10.);
            assert_eq!(r.onset.is_finite(), i == 2);
        }
    }
}
