//! One point per complete tenth of a second of mono PCM. The measurements are
//! properties of the mix, with no speaker attribution or speech classification.
use std::slice;

const RATE: f64 = 16_000.;
const WINDOW: usize = 1600;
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
}

/// Four Hann windows cover 100 ms. Retain only a coarse, level-independent
/// log spectrum for local clustering. No PCM leaves the stream.
fn spectrum(signal: &[f64; WINDOW]) -> [f32; 12] {
    const N: usize = 512;
    const EDGES: [usize; 13] = [3, 8, 13, 19, 26, 35, 47, 61, 78, 99, 126, 161, 205];
    const TAU: f64 = std::f64::consts::TAU;
    let mut energies = [0.; 12];
    for offset in [0, 363, 725, 1088] {
        let mut re = [0.; N];
        let mut im = [0.; N];
        for i in 0..N {
            let taper = 0.5 - 0.5 * (TAU * i as f64 / N as f64).cos();
            re[i.reverse_bits() >> (usize::BITS - 9)] = signal[offset + i] * taper;
        }
        let mut width = 2;
        while width <= N {
            let (si, co) = (-TAU / width as f64).sin_cos();
            for base in (0..N).step_by(width) {
                let (mut c, mut s) = (1., 0.);
                for j in base..base + width / 2 {
                    let k = j + width / 2;
                    let r = c * re[k] - s * im[k];
                    let i = c * im[k] + s * re[k];
                    re[k] = re[j] - r;
                    im[k] = im[j] - i;
                    re[j] += r;
                    im[j] += i;
                    (c, s) = (c * co - s * si, s * co + c * si);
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
    };
    let mean = samples.iter().map(|&s| s as f64).sum::<f64>() / WINDOW as f64;
    if !mean.is_finite() {
        return point;
    }
    let mut signal = [0.; WINDOW];
    let mut energy = 0.;
    for (out, &sample) in signal.iter_mut().zip(samples) {
        *out = sample as f64 - mean;
        energy += *out * *out;
    }
    if energy == 0. {
        return point;
    }
    point.level_db = 10. * (energy / WINDOW as f64).log10();
    if point.level_db < -55. {
        return point;
    }

    // Normalized autocorrelation on the central 50 ms. Compare the two
    // segments' energies as well as phase, reducing peaks from transients.
    // Check short lags too so a high tone cannot alias to a lower octave.
    let mut correlation = [0.; MAX_LAG + 2];
    const SPAN: usize = WINDOW / 2;
    for (lag, r) in correlation.iter_mut().enumerate() {
        let start = WINDOW / 4 - lag / 2;
        let mut product = 0.;
        let mut power = 0.;
        for i in start..start + SPAN {
            let x = signal[i];
            let y = signal[i + lag];
            product += x * y;
            power += x * x + y * y;
        }
        if power > 0. {
            *r = 2. * product / power;
        }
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
                if point.level_db >= -48. && !samples.iter().any(|v| v.abs() >= 0.995) {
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
}

#[no_mangle]
pub extern "C" fn telemio_voice_create() -> *mut Voice {
    Box::into_raw(Box::new(Voice {
        window: [0.; WINDOW],
        used: 0,
        last_start: -1.,
        expected: 0.,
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
    if start > stream.expected + JITTER {
        stream.used = 0;
    }
    stream.expected = start + count as f64 / RATE;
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
            points[written] = measure(&stream.window, start + read as f64 / RATE);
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
}
