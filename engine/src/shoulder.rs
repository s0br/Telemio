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

/// Sweep `step = 8..=80` (`rate = step * 0.5`) using a single `sin_cos` per
/// sample (`dω = TAU * 0.5 / 60`), three complex squarings to obtain `8 * dω`,
/// and a 4-wide ARM64 NEON f64 SoA recurrence. Defers head-motion energy to the
/// winning frequency only.
fn sweep_rates(rows: &[Row]) -> (f64, f64) {
    let n = rows.len();
    let mut s = [0.0f64; CAPACITY];
    let mut c = [0.0f64; CAPACITY];
    let mut ds = [0.0f64; CAPACITY];
    let mut dc = [0.0f64; CAPACITY];
    let mut y = [0.0f64; CAPACITY];

    const DOMEGA: f64 = TAU * 0.5 / 60.0;
    for i in 0..n {
        let r = rows[i];
        let (dsi, dci) = (r.t * DOMEGA).sin_cos();
        // z^2, z^4, z^8 via double-angle formulas: 8 * dω = ω0.
        let s2 = 2.0 * dsi * dci;
        let c2 = dci * dci - dsi * dsi;
        let s4 = 2.0 * s2 * c2;
        let c4 = c2 * c2 - s2 * s2;
        s[i] = 2.0 * s4 * c4;
        c[i] = c4 * c4 - s4 * s4;
        ds[i] = dsi;
        dc[i] = dci;
        y[i] = r.movement;
    }

    let mut best = (0.0f64, 0.0f64);
    for step in 8..=80 {
        let (ss, sc, cc, ys, yc) = step_accumulate_and_rotate(
            &mut s[..n],
            &mut c[..n],
            &ds[..n],
            &dc[..n],
            &y[..n],
            step < 80,
        );
        let determinant = ss * cc - sc * sc;
        if determinant > 1e-8 {
            let energy = (cc * ys * ys + ss * yc * yc - 2.0 * sc * ys * yc) / determinant;
            if energy > best.0 {
                best = (energy, step as f64 * 0.5);
            }
        }
    }
    best
}

#[inline(always)]
fn step_accumulate_and_rotate(
    s: &mut [f64],
    c: &mut [f64],
    ds: &[f64],
    dc: &[f64],
    y: &[f64],
    advance: bool,
) -> (f64, f64, f64, f64, f64) {
    let n = s.len();
    let mut i = 0usize;
    let (mut ss, mut sc, mut cc, mut ys, mut yc) = (0.0, 0.0, 0.0, 0.0, 0.0);
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{
            vaddq_f64, vaddvq_f64, vdupq_n_f64, vfmaq_f64, vfmsq_f64, vld1q_f64, vmulq_f64,
            vst1q_f64,
        };
        unsafe {
            let ps = s.as_mut_ptr();
            let pc = c.as_mut_ptr();
            let pds = ds.as_ptr();
            let pdc = dc.as_ptr();
            let py = y.as_ptr();
            let mut v_ss0 = vdupq_n_f64(0.0);
            let mut v_sc0 = vdupq_n_f64(0.0);
            let mut v_cc0 = vdupq_n_f64(0.0);
            let mut v_ys0 = vdupq_n_f64(0.0);
            let mut v_yc0 = vdupq_n_f64(0.0);
            let mut v_ss1 = vdupq_n_f64(0.0);
            let mut v_sc1 = vdupq_n_f64(0.0);
            let mut v_cc1 = vdupq_n_f64(0.0);
            let mut v_ys1 = vdupq_n_f64(0.0);
            let mut v_yc1 = vdupq_n_f64(0.0);
            while i + 4 <= n {
                let sv0 = vld1q_f64(ps.add(i));
                let cv0 = vld1q_f64(pc.add(i));
                let yv0 = vld1q_f64(py.add(i));
                let sv1 = vld1q_f64(ps.add(i + 2));
                let cv1 = vld1q_f64(pc.add(i + 2));
                let yv1 = vld1q_f64(py.add(i + 2));
                v_ss0 = vfmaq_f64(v_ss0, sv0, sv0);
                v_sc0 = vfmaq_f64(v_sc0, sv0, cv0);
                v_cc0 = vfmaq_f64(v_cc0, cv0, cv0);
                v_ys0 = vfmaq_f64(v_ys0, yv0, sv0);
                v_yc0 = vfmaq_f64(v_yc0, yv0, cv0);
                v_ss1 = vfmaq_f64(v_ss1, sv1, sv1);
                v_sc1 = vfmaq_f64(v_sc1, sv1, cv1);
                v_cc1 = vfmaq_f64(v_cc1, cv1, cv1);
                v_ys1 = vfmaq_f64(v_ys1, yv1, sv1);
                v_yc1 = vfmaq_f64(v_yc1, yv1, cv1);
                if advance {
                    let dsv0 = vld1q_f64(pds.add(i));
                    let dcv0 = vld1q_f64(pdc.add(i));
                    let dsv1 = vld1q_f64(pds.add(i + 2));
                    let dcv1 = vld1q_f64(pdc.add(i + 2));
                    vst1q_f64(ps.add(i), vfmaq_f64(vmulq_f64(sv0, dcv0), cv0, dsv0));
                    vst1q_f64(pc.add(i), vfmsq_f64(vmulq_f64(cv0, dcv0), sv0, dsv0));
                    vst1q_f64(ps.add(i + 2), vfmaq_f64(vmulq_f64(sv1, dcv1), cv1, dsv1));
                    vst1q_f64(pc.add(i + 2), vfmsq_f64(vmulq_f64(cv1, dcv1), sv1, dsv1));
                }
                i += 4;
            }
            ss += vaddvq_f64(vaddq_f64(v_ss0, v_ss1));
            sc += vaddvq_f64(vaddq_f64(v_sc0, v_sc1));
            cc += vaddvq_f64(vaddq_f64(v_cc0, v_cc1));
            ys += vaddvq_f64(vaddq_f64(v_ys0, v_ys1));
            yc += vaddvq_f64(vaddq_f64(v_yc0, v_yc1));
        }
    }
    while i < n {
        let sv = s[i];
        let cv = c[i];
        let yv = y[i];
        ss += sv * sv;
        sc += sv * cv;
        cc += cv * cv;
        ys += yv * sv;
        yc += yv * cv;
        if advance {
            let dsv = ds[i];
            let dcv = dc[i];
            s[i] = sv * dcv + cv * dsv;
            c[i] = cv * dcv - sv * dsv;
        }
        i += 1;
    }
    (ss, sc, cc, ys, yc)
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
    let (energy, rate) = sweep_rates(rows);
    if !(8.0..=32.).contains(&rate) || energy < total * 0.65 {
        return None;
    }
    // Compute exact full-window head energy and both half-window persistence checks
    // from one single sin_cos pass at the winning rate.
    let split = rows.partition_point(|r| r.t < 0.);
    let omega = TAU * rate / 60.;
    let eval_part = |part: &[Row]| {
        let (mut ss, mut sc, mut cc) = (0., 0., 0.);
        let (mut ys, mut yc, mut hs, mut hc) = (0., 0., 0., 0.);
        let mut power = 0.;
        for r in part {
            let (s, c) = (r.t * omega).sin_cos();
            ss += s * s;
            sc += s * c;
            cc += c * c;
            ys += r.movement * s;
            yc += r.movement * c;
            hs += r.head * s;
            hc += r.head * c;
            power += r.movement * r.movement;
        }
        (ss, sc, cc, ys, yc, hs, hc, power)
    };
    let a = eval_part(&rows[..split]);
    let b = eval_part(&rows[split..]);
    let det_all = (a.0 + b.0) * (a.2 + b.2) - (a.1 + b.1).powi(2);
    if det_all <= 1e-8 {
        return None;
    }
    let hs_all = a.5 + b.5;
    let hc_all = a.6 + b.6;
    let head_all =
        ((a.2 + b.2) * hs_all * hs_all + (a.0 + b.0) * hc_all * hc_all - 2. * (a.1 + b.1) * hs_all * hc_all)
            / det_all;
    if head_all > energy * 0.36 {
        return None;
    }
    for (ss, sc, cc, ys, yc, hs, hc, power) in [a, b] {
        let det = ss * cc - sc * sc;
        let (periodic, common) = if det <= 1e-8 {
            (0., 0.)
        } else {
            let inv = 1. / det;
            (
                (cc * ys * ys + ss * yc * yc - 2. * sc * ys * yc) * inv,
                (cc * hs * hs + ss * hc * hc - 2. * sc * hs * hc) * inv,
            )
        };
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
