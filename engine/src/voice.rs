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
/// factors in f32 so `spectrum()` runs 4-lane ARM64 NEON with zero trig calls.
struct FftTables {
    hann: [f32; 512],
    bitrev: [u16; 512],
    twiddle_cos: [f32; 512],
    twiddle_sin: [f32; 512],
}

fn fft_tables() -> &'static FftTables {
    static TABLES: OnceLock<FftTables> = OnceLock::new();
    TABLES.get_or_init(|| {
        const N: usize = 512;
        const TAU: f64 = std::f64::consts::TAU;
        let mut hann = [0.0f32; N];
        let mut bitrev = [0u16; N];
        for i in 0..N {
            hann[i] = (0.5 - 0.5 * (TAU * i as f64 / N as f64).cos()) as f32;
            bitrev[i] = (i.reverse_bits() >> (usize::BITS - 9)) as u16;
        }
        // Stage width w has half = w/2 twiddles stored at offset half..w.
        let mut twiddle_cos = [0.0f32; N];
        let mut twiddle_sin = [0.0f32; N];
        let mut width = 2;
        while width <= N {
            let half = width / 2;
            let step = -TAU / width as f64;
            for k in 0..half {
                let (s, c) = (step * k as f64).sin_cos();
                twiddle_cos[half + k] = c as f32;
                twiddle_sin[half + k] = s as f32;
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

/// 8-lag register-blocked ARM64 NEON f32 autocorrelation kernel (`ext.16b` +
/// 8-accumulator `fmla.4s`). Computes eight consecutive lags (`lag..lag+8`) for
/// even `lag` in a single pass over `signal_f32`, halving FMA count and cutting
/// L1 load traffic 4x vs 4-lag f64 NEON. Winning peaks are refined in exact f64.
#[inline(always)]
fn dot_products_8lags_800_f32(signal: &[f32; WINDOW], lag: usize) -> [f64; 8] {
    debug_assert!(lag % 2 == 0 && lag + 7 <= MAX_LAG + 1);
    let s = WINDOW / 4 - lag / 2;
    let t = s + lag;
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{vaddvq_f32, vdupq_n_f32, vextq_f32, vfmaq_f32, vld1q_f32};
        // Safety: for even lag in 0..=240, s in 280..=400 so s-3 >= 277 >= 0,
        // and t in 400..=520 so t + 804 <= 1324 < WINDOW (1600).
        unsafe {
            let pa = signal.as_ptr().add(s - 3);
            let pb = signal.as_ptr().add(t);
            let mut acc0 = vdupq_n_f32(0.0);
            let mut acc1 = vdupq_n_f32(0.0);
            let mut acc2 = vdupq_n_f32(0.0);
            let mut acc3 = vdupq_n_f32(0.0);
            let mut acc4 = vdupq_n_f32(0.0);
            let mut acc5 = vdupq_n_f32(0.0);
            let mut acc6 = vdupq_n_f32(0.0);
            let mut acc7 = vdupq_n_f32(0.0);

            let mut a_prev = vld1q_f32(pa);
            let mut b_prev = vld1q_f32(pb);
            let mut i = 0usize;
            while i < 800 {
                let a_next = vld1q_f32(pa.add(i + 4));
                let b_next = vld1q_f32(pb.add(i + 4));

                let a0 = vextq_f32::<3>(a_prev, a_next); // s, s+1, s+2, s+3
                let a1 = vextq_f32::<2>(a_prev, a_next); // s-1, s, s+1, s+2
                let a2 = vextq_f32::<1>(a_prev, a_next); // s-2, s-1, s, s+1
                let a3 = a_prev;                          // s-3, s-2, s-1, s

                let b0 = b_prev;                          // t, t+1, t+2, t+3
                let b1 = vextq_f32::<1>(b_prev, b_next); // t+1, t+2, t+3, t+4
                let b2 = vextq_f32::<2>(b_prev, b_next); // t+2, t+3, t+4, t+5
                let b3 = vextq_f32::<3>(b_prev, b_next); // t+3, t+4, t+5, t+6
                let b4 = b_next;                          // t+4, t+5, t+6, t+7

                acc0 = vfmaq_f32(acc0, a0, b0);
                acc1 = vfmaq_f32(acc1, a0, b1);
                acc2 = vfmaq_f32(acc2, a1, b1);
                acc3 = vfmaq_f32(acc3, a1, b2);
                acc4 = vfmaq_f32(acc4, a2, b2);
                acc5 = vfmaq_f32(acc5, a2, b3);
                acc6 = vfmaq_f32(acc6, a3, b3);
                acc7 = vfmaq_f32(acc7, a3, b4);

                a_prev = a_next;
                b_prev = b_next;
                i += 4;
            }
            [
                vaddvq_f32(acc0) as f64,
                vaddvq_f32(acc1) as f64,
                vaddvq_f32(acc2) as f64,
                vaddvq_f32(acc3) as f64,
                vaddvq_f32(acc4) as f64,
                vaddvq_f32(acc5) as f64,
                vaddvq_f32(acc6) as f64,
                vaddvq_f32(acc7) as f64,
            ]
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        let mut out = [0.0f64; 8];
        for d in 0..8 {
            let l = lag + d;
            let st = WINDOW / 4 - l / 2;
            let mut sum = 0.0f64;
            for i in 0..800 {
                sum += signal[st + i] as f64 * signal[st + l + i] as f64;
            }
            out[d] = sum;
        }
        out
    }
}

/// Single-pass ARM64 NEON sum (in exact f64) and max absolute value over 1600 f32 samples.
#[inline(always)]
fn sum_and_max_abs(samples: &[f32; WINDOW]) -> (f64, f32) {
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{
            vabsq_f32, vaddq_f64, vaddvq_f64, vcvt_f64_f32, vcvt_high_f64_f32, vdupq_n_f32,
            vdupq_n_f64, vld1q_f32, vmaxq_f32, vmaxvq_f32,
        };
        unsafe {
            let p = samples.as_ptr();
            let mut sum0 = vdupq_n_f64(0.0);
            let mut sum1 = vdupq_n_f64(0.0);
            let mut sum2 = vdupq_n_f64(0.0);
            let mut sum3 = vdupq_n_f64(0.0);
            let mut mx0 = vdupq_n_f32(0.0);
            let mut mx1 = vdupq_n_f32(0.0);
            let mut i = 0usize;
            while i < WINDOW {
                let v0 = vld1q_f32(p.add(i));
                let v1 = vld1q_f32(p.add(i + 4));
                mx0 = vmaxq_f32(mx0, vabsq_f32(v0));
                mx1 = vmaxq_f32(mx1, vabsq_f32(v1));
                sum0 = vaddq_f64(sum0, vcvt_f64_f32(std::arch::aarch64::vget_low_f32(v0)));
                sum1 = vaddq_f64(sum1, vcvt_high_f64_f32(v0));
                sum2 = vaddq_f64(sum2, vcvt_f64_f32(std::arch::aarch64::vget_low_f32(v1)));
                sum3 = vaddq_f64(sum3, vcvt_high_f64_f32(v1));
                i += 8;
            }
            let sum = vaddvq_f64(vaddq_f64(vaddq_f64(sum0, sum1), vaddq_f64(sum2, sum3)));
            let max_abs = vmaxvq_f32(vmaxq_f32(mx0, mx1));
            (sum, max_abs)
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        let mut sum = 0.0f64;
        let mut max_abs = 0.0f32;
        for &s in samples {
            sum += s as f64;
            let a = s.abs();
            if a > max_abs {
                max_abs = a;
            }
        }
        (sum, max_abs)
    }
}

#[inline(always)]
fn dot_product_800_f32_to_f64(a: &[f32], b: &[f32]) -> f64 {
    debug_assert!(a.len() >= 800 && b.len() >= 800);
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{vaddq_f32, vaddvq_f32, vdupq_n_f32, vfmaq_f32, vld1q_f32};
        unsafe {
            let pa = a.as_ptr();
            let pb = b.as_ptr();
            let mut acc0 = vdupq_n_f32(0.0);
            let mut acc1 = vdupq_n_f32(0.0);
            let mut acc2 = vdupq_n_f32(0.0);
            let mut acc3 = vdupq_n_f32(0.0);
            let mut i = 0usize;
            while i < 800 {
                acc0 = vfmaq_f32(acc0, vld1q_f32(pa.add(i)), vld1q_f32(pb.add(i)));
                acc1 = vfmaq_f32(acc1, vld1q_f32(pa.add(i + 4)), vld1q_f32(pb.add(i + 4)));
                acc2 = vfmaq_f32(acc2, vld1q_f32(pa.add(i + 8)), vld1q_f32(pb.add(i + 8)));
                acc3 = vfmaq_f32(acc3, vld1q_f32(pa.add(i + 12)), vld1q_f32(pb.add(i + 12)));
                i += 16;
            }
            vaddvq_f32(vaddq_f32(vaddq_f32(acc0, acc1), vaddq_f32(acc2, acc3))) as f64
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        let mut s = 0.0f64;
        for i in 0..800 {
            s += a[i] as f64 * b[i] as f64;
        }
        s
    }
}

/// Exact f64 dot product of `(a[i] - mean) * (b[i] - mean)` directly from f32 PCM
/// for 3-point peak refinement without materializing a 12.8 KiB f64 signal buffer.
#[inline(always)]
fn dot_product_centered_800(a: &[f32], b: &[f32], mean: f64) -> f64 {
    debug_assert!(a.len() >= 800 && b.len() >= 800);
    #[cfg(target_arch = "aarch64")]
    {
        use std::arch::aarch64::{
            vaddq_f64, vaddvq_f64, vcvt_f64_f32, vcvt_high_f64_f32, vdupq_n_f64, vfmaq_f64,
            vget_low_f32, vld1q_f32, vsubq_f64,
        };
        unsafe {
            let pa = a.as_ptr();
            let pb = b.as_ptr();
            let vm = vdupq_n_f64(mean);
            let mut acc0 = vdupq_n_f64(0.0);
            let mut acc1 = vdupq_n_f64(0.0);
            let mut acc2 = vdupq_n_f64(0.0);
            let mut acc3 = vdupq_n_f64(0.0);
            let mut i = 0usize;
            while i < 800 {
                let va0 = vld1q_f32(pa.add(i));
                let vb0 = vld1q_f32(pb.add(i));
                let va1 = vld1q_f32(pa.add(i + 4));
                let vb1 = vld1q_f32(pb.add(i + 4));
                acc0 = vfmaq_f64(
                    acc0,
                    vsubq_f64(vcvt_f64_f32(vget_low_f32(va0)), vm),
                    vsubq_f64(vcvt_f64_f32(vget_low_f32(vb0)), vm),
                );
                acc1 = vfmaq_f64(
                    acc1,
                    vsubq_f64(vcvt_high_f64_f32(va0), vm),
                    vsubq_f64(vcvt_high_f64_f32(vb0), vm),
                );
                acc2 = vfmaq_f64(
                    acc2,
                    vsubq_f64(vcvt_f64_f32(vget_low_f32(va1)), vm),
                    vsubq_f64(vcvt_f64_f32(vget_low_f32(vb1)), vm),
                );
                acc3 = vfmaq_f64(
                    acc3,
                    vsubq_f64(vcvt_high_f64_f32(va1), vm),
                    vsubq_f64(vcvt_high_f64_f32(vb1), vm),
                );
                i += 8;
            }
            vaddvq_f64(vaddq_f64(vaddq_f64(acc0, acc1), vaddq_f64(acc2, acc3)))
        }
    }
    #[cfg(not(target_arch = "aarch64"))]
    {
        let mut s = 0.0f64;
        for i in 0..800 {
            s += (a[i] as f64 - mean) * (b[i] as f64 - mean);
        }
        s
    }
}

/// Four Hann windows cover 100 ms. Retain only a coarse, level-independent
/// log spectrum for local clustering. No PCM leaves the stream.
///
/// Packs pairs of real 512-point windows `(seg_a, seg_b)` into a single complex
/// 512-point FFT (`z = a + i*b`) and runs 4-lane ARM64 NEON f32 butterflies.
fn spectrum(signal: &[f32; WINDOW]) -> [f32; 12] {
    const N: usize = 512;
    const EDGES: [usize; 13] = [3, 8, 13, 19, 26, 35, 47, 61, 78, 99, 126, 161, 205];
    let tables = fft_tables();
    let mut energies = [0.0f64; 12];
    for (off_a, off_b) in [(0usize, 363usize), (725usize, 1088usize)] {
        let mut re = [0.0f32; N];
        let mut im = [0.0f32; N];
        let seg_a = &signal[off_a..off_a + N];
        let seg_b = &signal[off_b..off_b + N];
        for i in 0..N {
            let h = tables.hann[i];
            let dst = tables.bitrev[i] as usize;
            re[dst] = seg_a[i] * h;
            im[dst] = seg_b[i] * h;
        }
        // Fused width=2 & width=4 radix-4 stage (twiddles +/-1, +/-i).
        for base in (0..N).step_by(4) {
            let a0r = re[base] + re[base + 1];
            let a0i = im[base] + im[base + 1];
            let a1r = re[base] - re[base + 1];
            let a1i = im[base] - im[base + 1];
            let b0r = re[base + 2] + re[base + 3];
            let b0i = im[base + 2] + im[base + 3];
            let b1r = re[base + 2] - re[base + 3];
            let b1i = im[base + 2] - im[base + 3];
            re[base] = a0r + b0r;
            im[base] = a0i + b0i;
            re[base + 2] = a0r - b0r;
            im[base + 2] = a0i - b0i;
            re[base + 1] = a1r + b1i;
            im[base + 1] = a1i - b1r;
            re[base + 3] = a1r - b1i;
            im[base + 3] = a1i + b1r;
        }
        // Stages width = 8..=512 (half >= 4, exact multiples of 4 for ARM64 NEON f32).
        let mut width = 8;
        while width <= N {
            let half = width / 2;
            let tc = &tables.twiddle_cos[half..width];
            let ts = &tables.twiddle_sin[half..width];
            #[cfg(target_arch = "aarch64")]
            {
                use std::arch::aarch64::{
                    vaddq_f32, vfmaq_f32, vfmsq_f32, vld1q_f32, vmulq_f32, vst1q_f32, vsubq_f32,
                };
                unsafe {
                    let pre = re.as_mut_ptr();
                    let pim = im.as_mut_ptr();
                    let ptc = tc.as_ptr();
                    let pts = ts.as_ptr();
                    let mut base = 0usize;
                    while base < N {
                        let mut m = 0usize;
                        while m < half {
                            let j = base + m;
                            let k = j + half;
                            let c = vld1q_f32(ptc.add(m));
                            let s = vld1q_f32(pts.add(m));
                            let rk = vld1q_f32(pre.add(k));
                            let ik = vld1q_f32(pim.add(k));
                            let rj = vld1q_f32(pre.add(j));
                            let ij = vld1q_f32(pim.add(j));
                            let r = vfmsq_f32(vmulq_f32(c, rk), s, ik);
                            let ii = vfmaq_f32(vmulq_f32(c, ik), s, rk);
                            vst1q_f32(pre.add(j), vaddq_f32(rj, r));
                            vst1q_f32(pim.add(j), vaddq_f32(ij, ii));
                            vst1q_f32(pre.add(k), vsubq_f32(rj, r));
                            vst1q_f32(pim.add(k), vsubq_f32(ij, ii));
                            m += 4;
                        }
                        base += width;
                    }
                }
            }
            #[cfg(not(target_arch = "aarch64"))]
            {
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
            }
            width *= 2;
        }
        for (band, bounds) in EDGES.windows(2).enumerate() {
            let mut sum = 0.0f64;
            for i in bounds[0]..bounds[1] {
                let m = N - i;
                let ri = re[i] as f64;
                let ii = im[i] as f64;
                let rm = re[m] as f64;
                let im_ = im[m] as f64;
                sum += ri * ri + ii * ii + rm * rm + im_ * im_;
            }
            energies[band] += 0.5 * sum;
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
fn perturbation(signal: &[f32; WINDOW], period: f64) -> Option<(f64, f64)> {
    fn peak(signal: &[f32], start: usize, end: usize) -> Option<f64> {
        let i = (start..=end).max_by(|&i, &j| signal[i].total_cmp(&signal[j]))?;
        let (l, c, r) = (signal[i - 1] as f64, signal[i] as f64, signal[i + 1] as f64);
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
            .fold((f32::INFINITY, f32::NEG_INFINITY), |(lo, hi), &v| {
                (lo.min(v), hi.max(v))
            });
        let amplitude = (hi - lo) as f64;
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
    let (sum, max_abs) = sum_and_max_abs(samples);
    let mean = sum / WINDOW as f64;
    // Match the TelemioVoicePoint flag bits. Digital zeros were actually
    // observed, unlike invalid PCM or a missing packet.
    if !mean.is_finite() {
        point.flags = 4;
        return point;
    }
    if max_abs >= 0.995 {
        point.flags |= 2;
    }
    if max_abs == 0.0 {
        point.flags = 1;
        return point;
    }
    let mut signal_f32 = [0.0f32; WINDOW];
    let mut prefix_sq = [0.0f64; WINDOW + 1];
    let mut energy = 0.0f64;
    for (i, &sample) in samples.iter().enumerate() {
        let v = sample as f64 - mean;
        signal_f32[i] = v as f32;
        energy += v * v;
        prefix_sq[i + 1] = energy;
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
    // Prefix sums evaluate both segment energies in O(1); 8-lag register-blocked
    // ARM64 NEON f32 computes 8 lags per scan, with exact f64 peak refinement.
    let mut correlation = [0.; MAX_LAG + 2];
    const SPAN: usize = WINDOW / 2;
    let mut lag = 0usize;
    while lag + 8 <= correlation.len() {
        let products = dot_products_8lags_800_f32(&signal_f32, lag);
        for d in 0..8 {
            let l = lag + d;
            let start = WINDOW / 4 - l / 2;
            let power = (prefix_sq[start + SPAN] - prefix_sq[start])
                + (prefix_sq[start + l + SPAN] - prefix_sq[start + l]);
            if power > 0. {
                correlation[l] = 2. * products[d] / power;
            }
        }
        lag += 8;
    }
    while lag < correlation.len() {
        let start = WINDOW / 4 - lag / 2;
        let power = (prefix_sq[start + SPAN] - prefix_sq[start])
            + (prefix_sq[start + lag + SPAN] - prefix_sq[start + lag]);
        if power > 0. {
            let product = dot_product_800_f32_to_f64(
                &signal_f32[start..start + SPAN],
                &signal_f32[start + lag..start + lag + SPAN],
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
        let a_approx = correlation[lag - 1];
        let b_approx = correlation[lag];
        let c_approx = correlation[lag + 1];
        if b_approx >= threshold && b_approx > a_approx && b_approx >= c_approx {
            // Refine the 3-point peak in exact f64 (centered from original PCM)
            // for bit-accurate pitch & harmonicity without materializing a 12.8 KiB f64 buffer.
            let exact_r = |l: usize| -> f64 {
                let start = WINDOW / 4 - l / 2;
                let power = (prefix_sq[start + SPAN] - prefix_sq[start])
                    + (prefix_sq[start + l + SPAN] - prefix_sq[start + l]);
                if power > 0. {
                    let product = dot_product_centered_800(
                        &samples[start..start + SPAN],
                        &samples[start + l..start + l + SPAN],
                        mean,
                    );
                    2. * product / power
                } else {
                    0.
                }
            };
            let a = exact_r(lag - 1);
            let b = exact_r(lag);
            let c = exact_r(lag + 1);
            let delta = 0.5 * (a - c) / (a - 2. * b + c);
            let pitch = RATE / (lag as f64 + delta);
            if (64.95..=400.05).contains(&pitch) {
                point.pitch_hz = pitch.clamp(65., 400.);
                let coherence = (b + 0.25 * delta * (c - a)).min(0.999999);
                if point.level_db >= -48. && point.flags == 0 {
                    point.spectrum = spectrum(&signal_f32);
                    point.harmonicity_db = 10. * (coherence / (1. - coherence)).log10();
                    if coherence >= 0.90 {
                        if let Some((jitter, shimmer)) = perturbation(&signal_f32, RATE / pitch) {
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
