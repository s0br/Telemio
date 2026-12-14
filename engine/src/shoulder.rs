//! Periodic, bilateral vertical shoulder movement in screen space. A track
//! can have many causes of movement. This measures only the geometry.
use std::f64::consts::TAU;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Point {
    time: f64,
    left: f64,
    right: f64,
    x: f64,
    width: f64,
    head: f64,
    height: f64,
}

abi_layout!(
    Point,
    56,
    time = 0,
    left = 8,
    right = 16,
    x = 24,
    width = 32,
    head = 40,
    height = 48
);

const CAPACITY: usize = 128;
const MIN_POINTS: usize = 72;

#[derive(Clone, Copy, Default)]
struct Row {
    t: f64,
    movement: f64,
    head: f64,
}

/// Fit sin and cos at the original observation times. The two basis vectors
/// are not orthogonal on an irregular clock, so solve the full 2x2 system.
/// Return explained energy in shoulder motion and simultaneous head motion.
fn fit(rows: &[Row], rate: f64) -> (f64, f64) {
    let omega = TAU * rate / 60.;
    let (mut ss, mut sc, mut cc) = (0., 0., 0.);
    let (mut ys, mut yc, mut hs, mut hc) = (0., 0., 0., 0.);
    for r in rows {
        let (s, c) = (r.t * omega).sin_cos();
        ss += s * s;
        sc += s * c;
        cc += c * c;
        ys += r.movement * s;
        yc += r.movement * c;
        hs += r.head * s;
        hc += r.head * c;
    }
    let determinant = ss * cc - sc * sc;
    if determinant <= 1e-8 {
        return (0., 0.);
    }
    let energy = |s: f64, c: f64| (cc * s * s + ss * c * c - 2. * sc * s * c) / determinant;
    (energy(ys, yc), energy(hs, hc))
}

fn estimate(samples: &[Point]) -> Option<f64> {
    let first = *samples.first()?;
    let duration = samples.last()?.time - first.time;
    if !(24. - 1e-6..=25.).contains(&duration) {
        return None;
    }
    let n = samples.len() as f64;
    let mut rows = [Row::default(); CAPACITY];
    let rows = &mut rows[..samples.len()];
    let (mut sum_t, mut sum_left, mut sum_right, mut sum_head) = (0., 0., 0., 0.);
    for (i, p) in samples.iter().enumerate() {
        // Limit gaps, zoom, tile changes, horizontal movement and sudden jumps.
        if !(0.0..=f64::MAX).contains(&p.time)
            || ![p.left, p.right, p.head, p.x]
                .iter()
                .all(|x| (0.0..=1.).contains(x))
            || !(0.045..=1.).contains(&p.width)
            || !(0.06..=1.).contains(&p.height)
            || !(0.83..=1.17).contains(&(p.width / first.width))
            || !(0.80..=1.20).contains(&(p.height / first.height))
            || (p.x - first.x).abs() > first.width * 0.17
        {
            return None;
        }
        if i > 0 {
            let last = samples[i - 1];
            if !(0.15..=0.65).contains(&(p.time - last.time))
                || (p.left - last.left).abs().max((p.right - last.right).abs())
                    > first.height * 0.09
                // A brief framing jump may be inside the absolute 25-second
                // bounds. Do not let a returning camera inherit a prior phase.
                || (p.x - last.x).abs() > first.width * 0.10
                || (p.width - last.width).abs() > first.width * 0.11
                || (p.height - last.height).abs() > first.height * 0.13
            {
                return None;
            }
        }
        sum_t += p.time - first.time;
        sum_left += p.left;
        sum_right += p.right;
        sum_head += p.head;
    }

    // Normalize to one fixed scale, since a changing detected face height
    // must not inject a periodic signal into stationary shoulders.
    let (mut tt, mut ty, mut th) = (0., 0., 0.);
    let mut difference = 0.;
    for (p, r) in samples.iter().zip(rows.iter_mut()) {
        let left = (p.left - sum_left / n) / first.height;
        let right = (p.right - sum_right / n) / first.height;
        r.t = p.time - first.time - sum_t / n;
        r.movement = (left + right) * 0.5;
        r.head = (p.head - sum_head / n) / first.height;
        difference += (left - right).powi(2);
        tt += r.t * r.t;
        ty += r.t * r.movement;
        th += r.t * r.head;
    }
    let mut total = 0.;
    for r in rows.iter_mut() {
        r.movement -= ty / tt * r.t;
        r.head -= th / tt * r.t;
        total += r.movement.powi(2);
    }
    // Reject noise floors, large gestures and unilateral movement.
    if !(0.004..=0.060).contains(&(total / n).sqrt()) || difference > total * 0.90 {
        return None;
    }
    // Search a wider band than we report to avoid clipping out-of-band peaks.
    let mut best = (0., 0., 0.);
    for step in 8..=80 {
        let rate = step as f64 * 0.5;
        let (energy, head) = fit(rows, rate);
        if energy > best.0 {
            best = (energy, rate, head);
        }
    }
    let (energy, rate, head) = best;
    if !(8.0..=32.).contains(&rate) || energy < total * 0.65 || head > energy * 0.36 {
        return None;
    }
    // Require persistence through both halves, rejecting short bursts.
    let split = rows.partition_point(|r| r.t < 0.);
    for part in [&rows[..split], &rows[split..]] {
        let power = part.iter().map(|r| r.movement.powi(2)).sum::<f64>();
        // A short interval of camera motion can disappear in the full-window fit.
        let (periodic, common) = fit(part, rate);
        if power < total * 0.25 || periodic < power * 0.50 || common > periodic * 0.36 {
            return None;
        }
    }
    Some(rate)
}

/// # Safety
/// Pass a valid, initialized array of count points for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn telemio_shoulder_rate(points: *const Point, count: usize) -> f64 {
    if points.is_null() || !(MIN_POINTS..=CAPACITY).contains(&count) {
        return f64::NAN;
    }
    estimate(std::slice::from_raw_parts(points, count)).unwrap_or(f64::NAN)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn trace(rate: f64) -> Vec<Point> {
        (0..=100)
            .map(|i| {
                let t = i as f64 * 0.243 + 0.015 * (i as f64 * 0.4).sin();
                let y = 0.70 + 0.005 * (t * TAU * rate / 60.).sin() + 0.0003 * t;
                Point {
                    time: 1200. + t,
                    left: y + 0.0008 * (t * 6.3).sin(),
                    right: y - 0.01 + 0.0009 * (t * 5.4).cos(),
                    x: 0.5,
                    width: 0.22,
                    head: 0.4,
                    height: 0.24,
                }
            })
            .collect()
    }

    fn rate(points: &[Point]) -> f64 {
        unsafe { telemio_shoulder_rate(points.as_ptr(), points.len()) }
    }

    #[test]
    fn recovers_bilateral_movement_with_jitter_drift_and_missing_readings() {
        for expected in [8., 11.6, 20., 24.25, 31.8] {
            let mut points = trace(expected);
            points.remove(14);
            points.remove(77);
            let measured = rate(&points);
            assert!(
                (measured - expected).abs() < 0.51,
                "{expected} -> {measured}"
            );
        }
    }

    #[test]
    fn rejects_camera_motion_gestures_and_unstable_tracking() {
        for variant in 0..7 {
            let mut points = trace(15.);
            for (i, p) in points.iter_mut().enumerate() {
                match variant {
                    0 => p.head = p.left - 0.30,
                    1 => p.right = 0.69,
                    2 => p.right = 1.4 - p.left,
                    3 if i > 70 => p.width *= 1.3,
                    4 if i > 40 => p.x -= 0.15,
                    5 if i < 45 => {
                        p.left = 0.70;
                        p.right = 0.69;
                    }
                    6 if i == 43 => p.left += 0.1,
                    _ => {}
                }
            }
            assert!(rate(&points).is_nan(), "variant {variant}");
        }
    }

    #[test]
    fn rejects_common_motion_confined_to_either_half() {
        for first in [true, false] {
            let mut points = trace(15.);
            for (i, p) in points.iter_mut().enumerate() {
                if (i < 50) == first {
                    p.head += 0.85 * 0.005 * ((p.time - 1200.) * TAU * 15. / 60.).sin();
                }
            }
            assert!(rate(&points).is_nan());
        }
    }

    #[test]
    fn no_rate_from_static_out_of_band_noise_or_nonstationary_motion() {
        for outside in [0., 6., 36.] {
            assert!(rate(&trace(outside)).is_nan());
        }
        let mut noise = trace(0.);
        let mut switched = trace(12.);
        let fast = trace(27.);
        let mut seed = 33_u32;
        for (i, p) in noise.iter_mut().enumerate() {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            p.left += 0.01 * seed as f64 / u32::MAX as f64;
            p.right = p.left - 0.01;
            if i >= 50 {
                switched[i] = fast[i];
            }
        }
        assert!(rate(&noise).is_nan());
        assert!(rate(&switched).is_nan());
    }

    #[test]
    fn rejects_single_frame_pans_and_scale_pulses_inside_global_bounds() {
        for variant in 0..3 {
            let mut points = trace(16.);
            match variant {
                0 => points[60].x += 0.03,
                1 => points[60].width *= 1.13,
                _ => points[60].height *= 0.84,
            }
            assert!(rate(&points).is_nan(), "variant {variant}");
        }
    }

    #[test]
    fn rejects_bad_ffi_counts_and_noncontinuous_samples() {
        assert!(unsafe { telemio_shoulder_rate(std::ptr::null(), 90) }.is_nan());
        assert!(rate(&[]).is_nan());
        let mut points = trace(16.);
        assert!(rate(&points[..95]).is_nan());
        let mut bad = points.clone();
        bad[30].time = bad[29].time;
        assert!(rate(&bad).is_nan());
        bad[30].time = f64::NAN;
        assert!(rate(&bad).is_nan());
        bad[30] = points[30];
        bad[30].left = f64::NAN;
        assert!(rate(&bad).is_nan());
        points.drain(20..24);
        assert!(rate(&points).is_nan());
    }
}
