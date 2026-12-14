//! One point per complete tenth of a second of mono PCM. The measurements are
//! properties of the mix, with no speaker attribution or speech classification.
use std::slice;
use std::sync::OnceLock;

const RATE: f64 = 16_000.;
const WINDOW: usize = 1600;
const _: () = assert!(WINDOW == 1600);
abi_layout!(
    VoicePoint,
    104,
    time = 0,
    pitch_hz = 8,
    level_db = 16,
    jitter_percent = 24,
    shimmer_percent = 32,
    harmonicity_db = 40,
    spectrum = 48,
    flags = 96
);

const MAX_LAG: usize = 247; // 65 Hz, rounded up
const JITTER: f64 = 0.002;

#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct VoicePoint {
    time: f64,
    pitch_hz: f64,
    level_db: f64,
    jitter_percent: f64,
    shimmer_percent: f64,
    harmonicity_db: f64,
    spectrum: [f32; 12],
    flags: u32,
}

/// Precomputed 512-point Hann window, bit-reversal map, and radix-2 twiddle
/// factors so `spectrum()` performs zero trig calls per voiced window.
struct FftTables {
    hann: [f64; 512],
    bitrev: [u16; 512],
    twiddle_cos: [f64; 512],
    twiddle_sin: [f64; 512],
}

fn fft_tables() -> &'static FftTables {
    static TABLES: OnceLock<FftTables> = OnceLock::new();
    TABLES.get_or_init(|| {
        const N: usize = 512;
        const TAU: f64 = std::f64::consts::TAU;
        let mut hann = [0.; N];
        let mut bitrev = [0u16; N];
        for i in 0..N {
            hann[i] = 0.5 - 0.5 * (TAU * i as f64 / N as f64).cos();
            bitrev[i] = (i.reverse_bits() >> (usize::BITS - 9)) as u16;
        }
        // Stage width w has half = w/2 twiddles stored at offset half..w.
        let mut twiddle_cos = [0.; N];
        let mut twiddle_sin = [0.; N];
        let mut width = 2;
        while width <= N {
            let half = width / 2;
            let step = -TAU / width as f64;
            for k in 0..half {
                let (s, c) = (step * k as f64).sin_cos();
                twiddle_cos[half + k] = c;
                twiddle_sin[half + k] = s;
            }
            width *= 2;
        }
        FftTables {
            hann,
            bitrev,
            twiddle_cos,
            twiddle_sin,
        }
    })
}

/// 4-lag register-blocked ARM64 NEON f64 autocorrelation kernel (`ext.16b` +
/// 8-accumulator `fmla.2d`). Computes four consecutive lags (`lag..lag+4`) for
/// even `lag` in a single pass over `signal`, cutting L1 cache load traffic 4x
/// while remaining mathematically equivalent to four separate 800-sample dots.
#[inline(always)]
fn dot_products_4lags_800(signal: &[f64; WINDOW], lag: usize) -> [f64; 4] {
    debug_assert!(lag % 2 == 0 && lag + 3 <= MAX_LAG + 1);
    let s = WINDOW / 4 - lag / 2;
    let t = s + lag;
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{
            vaddq_f64, vaddvq_f64, vdupq_n_f64, vextq_f64, vfmaq_f64, vld1q_f64,
        };
        // Safety: for even lag in 0..=244, s in 278..=400 so s-1 >= 277 >= 0,
        // and t in 400..=522 so t + 801 <= 1323 < WINDOW (1600).
        unsafe {
            let pa = signal.as_ptr().add(s - 1);
            let pb = signal.as_ptr().add(t);
            let mut acc0a = vdupq_n_f64(0.0);
            let mut acc0b = vdupq_n_f64(0.0);
            let mut acc1a = vdupq_n_f64(0.0);
            let mut acc1b = vdupq_n_f64(0.0);
            let mut acc2a = vdupq_n_f64(0.0);
            let mut acc2b = vdupq_n_f64(0.0);
            let mut acc3a = vdupq_n_f64(0.0);
            let mut acc3b = vdupq_n_f64(0.0);

            let mut a_prev = vld1q_f64(pa);
            let mut b_prev = vld1q_f64(pb);
            let mut i = 0usize;
            while i < 800 {
                let a_mid = vld1q_f64(pa.add(i + 2));
                let b_mid = vld1q_f64(pb.add(i + 2));
                let a0 = vextq_f64::<1>(a_prev, a_mid);
                let b1 = vextq_f64::<1>(b_prev, b_mid);
                acc0a = vfmaq_f64(acc0a, a0, b_prev);
                acc1a = vfmaq_f64(acc1a, a0, b1);
                acc2a = vfmaq_f64(acc2a, a_prev, b1);
                acc3a = vfmaq_f64(acc3a, a_prev, b_mid);

                let a_next = vld1q_f64(pa.add(i + 4));
                let b_next = vld1q_f64(pb.add(i + 4));
                let a0_2 = vextq_f64::<1>(a_mid, a_next);
                let b1_2 = vextq_f64::<1>(b_mid, b_next);
                acc0b = vfmaq_f64(acc0b, a0_2, b_mid);
                acc1b = vfmaq_f64(acc1b, a0_2, b1_2);
                acc2b = vfmaq_f64(acc2b, a_mid, b1_2);
                acc3b = vfmaq_f64(acc3b, a_mid, b_next);

                a_prev = a_next;
                b_prev = b_next;
                i += 4;
            }
            [
                vaddvq_f64(vaddq_f64(acc0a, acc0b)),
                vaddvq_f64(vaddq_f64(acc1a, acc1b)),
                vaddvq_f64(vaddq_f64(acc2a, acc2b)),
                vaddvq_f64(vaddq_f64(acc3a, acc3b)),
            ]
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        [
            dot_product_800(&signal[s..s + 800], &signal[t..t + 800]),
            dot_product_800(&signal[s..s + 800], &signal[t + 1..t + 801]),
            dot_product_800(&signal[s - 1..s + 799], &signal[t + 1..t + 801]),
            dot_product_800(&signal[s - 1..s + 799], &signal[t + 2..t + 802]),
        ]
    }
}

/// 8-element unrolled ARM64 NEON f64 dot product (`fmla.2d` across 4 vector
/// accumulators). Breaks LLVM's serial scalar fadd dependency chain while
/// preserving exact double-precision accuracy.
#[inline(always)]
fn dot_product_800(a: &[f64], b: &[f64]) -> f64 {
    debug_assert!(a.len() >= 800 && b.len() >= 800);
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{vaddq_f64, vaddvq_f64, vdupq_n_f64, vfmaq_f64, vld1q_f64};
        // Safety: a and b have at least 800 elements; aarch64 always supports NEON.
        unsafe {
            let pa = a.as_ptr();
            let pb = b.as_ptr();
            let mut acc0 = vdupq_n_f64(0.0);
            let mut acc1 = vdupq_n_f64(0.0);
            let mut acc2 = vdupq_n_f64(0.0);
            let mut acc3 = vdupq_n_f64(0.0);
            let mut i = 0usize;
            while i < 800 {
                acc0 = vfmaq_f64(acc0, vld1q_f64(pa.add(i)), vld1q_f64(pb.add(i)));
                acc1 = vfmaq_f64(acc1, vld1q_f64(pa.add(i + 2)), vld1q_f64(pb.add(i + 2)));
                acc2 = vfmaq_f64(acc2, vld1q_f64(pa.add(i + 4)), vld1q_f64(pb.add(i + 4)));
                acc3 = vfmaq_f64(acc3, vld1q_f64(pa.add(i + 6)), vld1q_f64(pb.add(i + 6)));
                i += 8;
            }
            let sum = vaddq_f64(vaddq_f64(acc0, acc1), vaddq_f64(acc2, acc3));
            vaddvq_f64(sum)
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        let mut s0 = 0.0;
        let mut s1 = 0.0;
        let mut s2 = 0.0;
        let mut s3 = 0.0;
        let mut i = 0usize;
        while i < 800 {
            s0 += a[i] * b[i];
            s1 += a[i + 1] * b[i + 1];
            s2 += a[i + 2] * b[i + 2];
            s3 += a[i + 3] * b[i + 3];
            i += 4;
        }
        (s0 + s1) + (s2 + s3)
    }
}

/// Four Hann windows cover 100 ms. Retain only a coarse, level-independent
/// log spectrum for local clustering. No PCM leaves the stream.
fn spectrum(signal: &[f64; WINDOW]) -> [f32; 12] {
    const N: usize = 512;
    const EDGES: [usize; 13] = [3, 8, 13, 19, 26, 35, 47, 61, 78, 99, 126, 161, 205];
    let tables = fft_tables();
    let mut energies = [0.; 12];
    for offset in [0, 363, 725, 1088] {
        let mut re = [0.; N];
        let mut im = [0.; N];
        let seg = &signal[offset..offset + N];
        for i in 0..N {
            re[tables.bitrev[i] as usize] = seg[i] * tables.hann[i];
        }
        let mut width = 2;
        while width <= N {
            let half = width / 2;
            let tc = &tables.twiddle_cos[half..width];
            let ts = &tables.twiddle_sin[half..width];
            for base in (0..N).step_by(width) {
                for m in 0..half {
                    let j = base + m;
                    let k = j + half;
                    let c = tc[m];
                    let s = ts[m];
                    let rk = re[k];
                    let ik = im[k];
                    let r = c * rk - s * ik;
                    let ii = c * ik + s * rk;
                    re[k] = re[j] - r;
                    im[k] = im[j] - ii;
                    re[j] += r;
                    im[j] += ii;
                }
            }
            width *= 2;
        }
        for (band, bounds) in EDGES.windows(2).enumerate() {
            for i in bounds[0]..bounds[1] {
                energies[band] += re[i] * re[i] + im[i] * im[i];
            }
        }
    }
    let total: f64 = energies.iter().sum();
    // A lone test tone or a narrow alarm should not create a presumed voice.
    if total <= 0. || energies.iter().filter(|&&e| e > total * 0.001).count() < 3 {
        return [f32::NAN; 12];
    }
    energies.map(|power| (10. * (power / total).max(1e-5).log10()) as f32)
}

/// Adjacent cycle changes on a stable, unclipped, periodic segment. Reject
/// ambiguous epoch matches instead of reporting subharmonics as perturbation.
fn perturbation(signal: &[f64; WINDOW], period: f64) -> Option<(f64, f64)> {
    fn peak(signal: &[f64], start: usize, end: usize) -> Option<f64> {
        let i = (start..=end).max_by(|&i, &j| signal[i].total_cmp(&signal[j]))?;
        let (l, c, r) = (signal[i - 1], signal[i], signal[i + 1]);
        if c <= 0. || c <= l || c < r {
            return None;
        }
        Some(i as f64 + 0.5 * (l - r) / (l + r - 2. * c))
    }
    let mut last = peak(signal, 1, period.ceil() as usize + 1)?;
    let (mut periods, mut amplitudes) = ([0.; 42], [0.; 42]);
    let mut n = 0;
    while last + 1.09 * period < (WINDOW - 2) as f64 && n < periods.len() {
        let next = peak(
            signal,
            (last + 0.92 * period).ceil() as usize,
            (last + 1.08 * period).floor() as usize,
        )?;
        let cycle = &signal[last.round() as usize..next.round() as usize];
        let (lo, hi) = cycle
            .iter()
            .fold((f64::INFINITY, f64::NEG_INFINITY), |(lo, hi), &v| {
                (lo.min(v), hi.max(v))
            });
        let amplitude = hi - lo;
        if amplitude <= 0. || (n > 0 && !(0.65..=1.55).contains(&(amplitude / amplitudes[n - 1]))) {
            return None;
        }
        periods[n] = next - last;
        amplitudes[n] = amplitude;
        n += 1;
        last = next;
    }
    if n < 5 {
        return None;
    }
    let variation = |v: &[f64]| {
        let change: f64 = v.windows(2).map(|p| (p[1] - p[0]).abs()).sum();
        100. * change / (n - 1) as f64 / (v.iter().sum::<f64>() / n as f64)
    };
    Some((variation(&periods[..n]), variation(&amplitudes[..n])))
}

fn measure(samples: &[f32; WINDOW], time: f64) -> VoicePoint {
    let mut point = VoicePoint {
        time,
        pitch_hz: f64::NAN,
        level_db: f64::NAN,
        jitter_percent: f64::NAN,
        shimmer_percent: f64::NAN,
        harmonicity_db: f64::NAN,
        spectrum: [f32::NAN; 12],
        flags: 0,
    };
    let mean = samples.iter().map(|&s| s as f64).sum::<f64>() / WINDOW as f64;
    // Match the TelemioVoicePoint flag bits. Digital zeros were actually
    // observed, unlike invalid PCM or a missing packet.
    if !mean.is_finite() {
        point.flags = 4;
        return point;
    }
    if samples.iter().any(|v| v.abs() >= 0.995) {
        point.flags |= 2;
    }
    let mut signal = [0.; WINDOW];
    let mut prefix_sq = [0.; WINDOW + 1];
    let mut energy = 0.;
    for (i, &sample) in samples.iter().enumerate() {
        let v = sample as f64 - mean;
        signal[i] = v;
        energy += v * v;
        prefix_sq[i + 1] = energy;
    }
    if energy == 0. {
        if samples.iter().all(|&v| v == 0.) {
            point.flags = 1;
        }
        return point;
    }
    point.level_db = 10. * (energy / WINDOW as f64).log10();
    if point.level_db < -55. {
        return point;
    }

    // Normalized autocorrelation on the central 50 ms. Compare the two
    // segments' energies as well as phase, reducing peaks from transients.
    // Check short lags too so a high tone cannot alias to a lower octave.
    // Prefix sums evaluate both segment energies in O(1); 4-lag register-blocked
    // ARM64 NEON fmla.2d + ext.16b computes 4 lags per scan with 4x fewer L1 loads.
    let mut correlation = [0.; MAX_LAG + 2];
    const SPAN: usize = WINDOW / 2;
    let mut lag = 0usize;
    while lag + 4 <= correlation.len() {
        let products = dot_products_4lags_800(&signal, lag);
        for d in 0..4 {
            let l = lag + d;
            let start = WINDOW / 4 - l / 2;
            let power = (prefix_sq[start + SPAN] - prefix_sq[start])
                + (prefix_sq[start + l + SPAN] - prefix_sq[start + l]);
            if power > 0. {
                correlation[l] = 2. * products[d] / power;
            }
        }
        lag += 4;
    }
    while lag < correlation.len() {
        let start = WINDOW / 4 - lag / 2;
        let power = (prefix_sq[start + SPAN] - prefix_sq[start])
            + (prefix_sq[start + lag + SPAN] - prefix_sq[start + lag]);
        if power > 0. {
            let product = dot_product_800(
                &signal[start..start + SPAN],
                &signal[start + lag..start + lag + SPAN],
            );
            correlation[lag] = 2. * product / power;
        }
        lag += 1;
    }
    // Take the earliest strong local peak to avoid octave errors. Select only
    // peaks after the initial positive lobe and interpolate between samples.
    let Some(zero) = correlation.iter().position(|&r| r <= 0.) else {
        return point;
    };
    let best = correlation[zero..].iter().copied().fold(0., f64::max);
    let threshold = (0.94 * best).max(0.76);
    for lag in (zero + 1)..=MAX_LAG {
        let a = correlation[lag - 1];
        let b = correlation[lag];
        let c = correlation[lag + 1];
        if b >= threshold && b > a && b >= c {
            let delta = 0.5 * (a - c) / (a - 2. * b + c);
            let pitch = RATE / (lag as f64 + delta);
            if (64.95..=400.05).contains(&pitch) {
                point.pitch_hz = pitch.clamp(65., 400.);
                let coherence = (b + 0.25 * delta * (c - a)).min(0.999999);
                if point.level_db >= -48. && point.flags == 0 {
                    point.spectrum = spectrum(&signal);
                    point.harmonicity_db = 10. * (coherence / (1. - coherence)).log10();
                    if coherence >= 0.90 {
                        if let Some((jitter, shimmer)) = perturbation(&signal, RATE / pitch) {
                            point.jitter_percent = jitter;
                            point.shimmer_percent = shimmer;
                        }
                    }
                }
            }
            break;
        }
    }
    point
}

pub struct Voice {
    window: [f32; WINDOW],
    used: usize,
    last_start: f64,
    expected: f64,
    segment_origin: f64,
    segment_windows: u64,
}

#[no_mangle]
pub extern "C" fn telemio_voice_create() -> *mut Voice {
    Box::into_raw(Box::new(Voice {
        window: [0.; WINDOW],
        used: 0,
        last_start: -1.,
        expected: 0.,
        segment_origin: 0.,
        segment_windows: 0,
    }))
}

/// # Safety
/// Pass a live, exclusively held handle from telemio_voice_create once or null.
#[no_mangle]
pub unsafe extern "C" fn telemio_voice_destroy(stream: *mut Voice) {
    if !stream.is_null() {
        drop(Box::from_raw(stream));
    }
}

/// # Safety
/// The caller exclusively holds a live stream, a separate readable samples
/// array of count floats and writable initialized output of capacity points.
#[no_mangle]
pub unsafe extern "C" fn telemio_voice_push(
    stream: *mut Voice,
    start: f64,
    samples: *const f32,
    count: usize,
    output: *mut VoicePoint,
    capacity: usize,
) -> usize {
    let Some(stream) = stream.as_mut() else {
        return 0;
    };
    let needed = count.div_ceil(WINDOW);
    if !start.is_finite()
        || start < 0.
        || start <= stream.last_start
        || start < stream.expected - JITTER
        || start + 1. / RATE == start
        || count == 0
        || count > isize::MAX as usize / size_of::<f32>()
        || samples.is_null()
        || output.is_null()
        || capacity < needed
    {
        return 0;
    }
    // Never join samples across a dropout, or invent measurements for the gap.
    if stream.last_start < 0. || start > stream.expected + JITTER {
        stream.used = 0;
        stream.segment_origin = start;
        stream.segment_windows = 0;
    }
    // A sequence of small timestamp errors can exceed the jitter allowance
    // even if adjacent packet stamps always appear plausible. Anchor the
    // comparison to the first sample of this segment, just like window ends.
    let consumed = stream.segment_windows * WINDOW as u64 + stream.used as u64;
    stream.expected = stream.segment_origin + (consumed as f64 + count as f64) / RATE;
    stream.last_start = start;
    let input = slice::from_raw_parts(samples, count);
    let points = slice::from_raw_parts_mut(output, needed);
    let mut read = 0;
    let mut written = 0;
    while read < count {
        let take = (count - read).min(WINDOW - stream.used);
        stream.window[stream.used..stream.used + take].copy_from_slice(&input[read..read + take]);
        stream.used += take;
        read += take;
        if stream.used == WINDOW {
            stream.segment_windows += 1;
            let end_time = stream.segment_origin + (stream.segment_windows as f64) * (WINDOW as f64 / RATE);
            points[written] = measure(&stream.window, end_time);
            written += 1;
            stream.used = 0;
        }
    }
    written
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(hz: f64, amplitude: f64) -> [f32; WINDOW] {
        std::array::from_fn(|i| {
            (amplitude * (std::f64::consts::TAU * hz * i as f64 / RATE).sin()) as f32
        })
    }

    #[test]
    fn finds_period_and_level_even_with_dc_and_harmonics() {
        for hz in [70., 112.8, 220., 385.] {
            let mut audio = tone(hz, 0.32);
            for (x, extra) in audio.iter_mut().zip(tone(2. * hz, 0.28)) {
                *x += extra + 0.2;
            }
            let point = measure(&audio, 1.);
            assert!(
                (point.pitch_hz - hz).abs() < 0.25,
                "{hz} measured as {}",
                point.pitch_hz
            );
        }
        assert!((measure(&tone(220., 0.5), 1.).level_db + 9.0309).abs() < 0.001);
    }

    #[test]
    fn silence_corruption_noise_and_out_of_range_have_no_pitch() {
        for input in [[0.; WINDOW], [0.5; WINDOW], [f32::NAN; WINDOW]] {
            let point = measure(&input, 1.);
            assert!(point.level_db.is_nan() && point.pitch_hz.is_nan());
        }
        let mut state = 42u32;
        let noise = std::array::from_fn(|_| {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            (state as i32) as f32 / i32::MAX as f32
        });
        for input in [noise, tone(130., 0.0001), tone(50., 0.5), tone(730., 0.6)] {
            let point = measure(&input, 1.);
            assert!(point.level_db.is_finite() && point.pitch_hz.is_nan());
        }
    }

    #[test]
    fn distinguishes_silent_invalid_and_clipped_audio() {
        assert_eq!(measure(&[0.; WINDOW], 0.1).flags, 1);
        assert_eq!(measure(&[f32::NAN; WINDOW], 0.1).flags, 4);
        assert_eq!(measure(&tone(200., 1.), 0.1).flags, 2);
        assert_eq!(measure(&tone(200., 0.25), 0.1).flags, 0);
    }

    #[test]
    fn undersized_output_does_not_advance_stream() {
        let stream = telemio_voice_create();
        let mut out = VoicePoint::default();
        let audio = tone(200., 0.5);
        unsafe {
            assert_eq!(
                telemio_voice_push(stream, 0., audio.as_ptr(), WINDOW, &mut out, 0),
                0
            );
            assert_eq!(
                telemio_voice_push(stream, 0., audio.as_ptr(), WINDOW, &mut out, 1),
                1
            );
            assert_eq!(out.time, 0.1);
            assert!((out.pitch_hz - 200.).abs() < 0.1);
            telemio_voice_destroy(stream);
        }
    }

    #[test]
    fn exact_512000_samples_yield_320_windows_ending_at_32s_across_chunk_sizes() {
        let total = 512_000usize;
        let signal: Vec<f32> = (0..total)
            .map(|i| (0.4 * (std::f64::consts::TAU * 200. * i as f64 / RATE).sin()) as f32)
            .collect();
        for chunk in [1600usize, 4096, 1365, 333, 799] {
            let stream = telemio_voice_create();
            let mut points = Vec::with_capacity(320);
            let mut offset = 0usize;
            while offset < total {
                let len = (total - offset).min(chunk);
                let cap = len.div_ceil(WINDOW);
                let mut out = vec![VoicePoint::default(); cap];
                let written = unsafe {
                    telemio_voice_push(
                        stream,
                        offset as f64 / RATE,
                        signal.as_ptr().add(offset),
                        len,
                        out.as_mut_ptr(),
                        cap,
                    )
                };
                points.extend_from_slice(&out[..written]);
                offset += len;
            }
            unsafe { telemio_voice_destroy(stream) };
            assert_eq!(points.len(), 320, "chunk={chunk}");
            assert!((points.first().unwrap().time - 0.1).abs() < 1e-9);
            assert!((points.last().unwrap().time - 32.0).abs() < 1e-9);
            for p in &points {
                assert_eq!(p.flags, 0);
                assert!((p.pitch_hz - 200.).abs() < 0.25);
            }
        }
    }

    #[test]
    fn gentle_stamp_drift_cannot_hide_a_missing_interval() {
        let voice = telemio_voice_create();
        let input = [0.0; 400];
        let mut out = VoicePoint::default();
        let mut stamps = Vec::new();
        for k in 0..8 {
            // Packet starts are 1.1 ms late per packet. No sequence of four
            // packets should be mistaken for a continuous full window.
            let n = unsafe {
                telemio_voice_push(voice, k as f64 * 0.0261, input.as_ptr(), input.len(), &mut out, 1)
            };
            if n > 0 {
                stamps.push(out.time);
            }
        }
        unsafe { telemio_voice_destroy(voice) };
        assert!(stamps.is_empty());
    }

    #[test]
    fn partial_tails_never_pad_and_discontinuities_never_bridge() {
        for (samples, expected_windows, expected_end) in
            [(32_640usize, 20usize, 2.0), (64_800usize, 40usize, 4.0)]
        {
            let signal = vec![0.0f32; samples];
            let stream = telemio_voice_create();
            let cap = samples.div_ceil(WINDOW);
            let mut out = vec![VoicePoint::default(); cap];
            let written = unsafe {
                telemio_voice_push(stream, 0., signal.as_ptr(), samples, out.as_mut_ptr(), cap)
            };
            unsafe { telemio_voice_destroy(stream) };
            assert_eq!(written, expected_windows);
            assert!((out[written - 1].time - expected_end).abs() < 1e-9);
            assert!(out[..written].iter().all(|p| p.flags == 1 && p.pitch_hz.is_nan()));
        }

        // Discontinuity: 1.05 s (16,800 samples) -> 10 windows + 800-sample tail,
        // then 1.0 s gap, then 1.0 s starting at 2.05 s -> 10 windows (tail dropped, gap preserved).
        let stream = telemio_voice_create();
        let a = vec![0.0f32; 16_800];
        let b = vec![0.0f32; 16_000];
        let mut out_a = vec![VoicePoint::default(); 11];
        let mut out_b = vec![VoicePoint::default(); 10];
        let (na, nb) = unsafe {
            let na = telemio_voice_push(stream, 0., a.as_ptr(), a.len(), out_a.as_mut_ptr(), out_a.len());
            let nb = telemio_voice_push(stream, 2.05, b.as_ptr(), b.len(), out_b.as_mut_ptr(), out_b.len());
            telemio_voice_destroy(stream);
            (na, nb)
        };
        assert_eq!(na, 10);
        assert_eq!(nb, 10);
        assert!((out_a[na - 1].time - 1.0).abs() < 1e-9);
        assert!((out_b[0].time - 2.15).abs() < 1e-9);
        assert!((out_b[nb - 1].time - 3.05).abs() < 1e-9);
    }
}
