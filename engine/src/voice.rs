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
}

fn measure(samples: &[f32; WINDOW], time: f64) -> VoicePoint {
    let mut point = VoicePoint {
        time,
        pitch_hz: f64::NAN,
        level_db: f64::NAN,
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
pub extern "C" fn ltm_voice_create() -> *mut Voice {
    Box::into_raw(Box::new(Voice {
        window: [0.; WINDOW],
        used: 0,
        last_start: -1.,
        expected: 0.,
    }))
}

/// # Safety
/// Pass a live, exclusively held handle from ltm_voice_create once or null.
#[no_mangle]
pub unsafe extern "C" fn ltm_voice_destroy(stream: *mut Voice) {
    if !stream.is_null() {
        drop(Box::from_raw(stream));
    }
}

/// # Safety
/// The caller exclusively holds a live stream, a separate readable samples
/// array of count floats and writable initialized output of capacity points.
#[no_mangle]
pub unsafe extern "C" fn ltm_voice_push(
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
        let stream = ltm_voice_create();
        let mut out = VoicePoint::default();
        let audio = tone(200., 0.5);
        unsafe {
            assert_eq!(
                ltm_voice_push(stream, 0., audio.as_ptr(), WINDOW, &mut out, 0),
                0
            );
            assert_eq!(
                ltm_voice_push(stream, 0., audio.as_ptr(), WINDOW, &mut out, 1),
                1
            );
            assert_eq!(out.time, 0.1);
            assert!((out.pitch_hz - 200.).abs() < 0.1);
            ltm_voice_destroy(stream);
        }
    }
}
