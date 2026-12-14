use super::{Detection, Track, MAX_FACES, MAX_TRACKS, RETENTION};

// A prediction across missed frames has less support than a direct observation.
// Use the same uncertainty margin for a return to the last observed position.
const REACQUISITION_PENALTY: f64 = 0.08;

fn pair_cost(b: Detection, ref_size: (f64, f64), d: Detection, dx: f64, dy: f64, dt: f64) -> f64 {
    let w = (d.width + b.width) * 0.5;
    let h = (d.height + b.height) * 0.5;
    let scale_curr = ((d.width - b.width).abs() / w).max((d.height - b.height).abs() / h);
    let rw = (d.width + ref_size.0) * 0.5;
    let rh = (d.height + ref_size.1) * 0.5;
    let scale_ref = ((d.width - ref_size.0).abs() / rw).max((d.height - ref_size.1).abs() / rh);
    let scale = scale_curr.min(scale_ref);
    let max_dist = 0.8 + dt.min(0.4);
    let distance = (dx / w).hypot(dy / h);
    if scale > 0.7 || distance > max_dist || !distance.is_finite() {
        return 2.;
    }
    let overlap = (w - dx.abs()).clamp(0., d.width.min(b.width))
        * (h - dy.abs()).clamp(0., d.height.min(b.height));
    let union = b.width * b.height + d.width * d.height - overlap;
    let iou = overlap / union.max(f64::MIN_POSITIVE);
    let norm_dist = distance / (max_dist / 0.8);
    0.45 * norm_dist + 0.32 * (1. - iou) + 0.35 * scale + 0.14 * dt / RETENTION
}

fn cost(track: &Track, d: Detection, time: f64, missed: bool) -> f64 {
    if !d.valid_box() {
        return 2.;
    }
    let b = track.bounds;
    let dt = time - track.seen;
    let (x, y) = b.center();
    let (nx, ny) = d.center();
    let horizon = if dt <= 0.22 {
        dt
    } else {
        (0.22 + (dt - 0.22) * 0.45).min(0.36)
    };
    let predicted = pair_cost(
        b,
        track.ref_size,
        d,
        nx - x - track.velocity.0 * horizon,
        ny - y - track.velocity.1 * horizon,
        dt,
    );
    // A fast-moving face can stop behind an obstruction in less than
    // 220 ms. Only use a second hypothesis after an actual missed frame,
    // a failed prediction, and re-entry inside the old box's central half.
    // Keep velocity-only assignment for ordinary crossings.
    if dt <= 0.22
        && (!missed
            || predicted < 1.
            || (nx - x).abs() > b.width * 0.25
            || (ny - y).abs() > b.height * 0.25)
    {
        return predicted;
    }
    // On longer gaps, retain the existing stationary alternative.
    let stationary = pair_cost(b, track.ref_size, d, nx - x, ny - y, dt);
    if stationary < 2. {
        predicted.min(stationary + REACQUISITION_PENALTY)
    } else {
        predicted
    }
}

// Rectangular Hungarian assignment. Every detection can choose a new identity
// at cost 1. Solve all pairings together so detection order cannot steal a match.
pub(super) fn match_boxes(
    tracks: &[Track],
    input: &[Detection],
    time: f64,
    previous_time: Option<f64>,
) -> [usize; MAX_FACES] {
    const COLS: usize = MAX_TRACKS + MAX_FACES + 1;
    let mut result = [usize::MAX; MAX_FACES];
    if tracks.is_empty() || input.is_empty() {
        return result;
    }
    let n = tracks.len() + input.len();
    let mut costs = [[1.; MAX_TRACKS]; MAX_FACES];
    for (i, &d) in input.iter().enumerate() {
        for (j, track) in tracks.iter().enumerate() {
            let missed = previous_time.is_some_and(|last| track.seen < last);
            let mut price = cost(track, d, time, missed);
            // A stale prediction can project directly onto a continuously
            // observed neighbor. Discount its advantage over a new track by a
            // fraction, keeping the original gates and unopposed matches.
            if missed && price < 1. {
                price += REACQUISITION_PENALTY * (1. - price);
            }
            costs[i][j] = price;
        }
    }
    let mut u = [0.; MAX_FACES + 1];
    let mut v = [0.; COLS];
    let mut row = [0; COLS];
    let mut prev = [0; COLS];
    for i in 1..=input.len() {
        row[0] = i;
        let mut j = 0;
        let mut best = [f64::INFINITY; COLS];
        let mut used = [false; COLS];
        loop {
            used[j] = true;
            let r = row[j];
            let mut delta = f64::INFINITY;
            let mut next = 0;
            for k in 1..=n {
                if used[k] {
                    continue;
                }
                let price = if k <= tracks.len() {
                    costs[r - 1][k - 1]
                } else {
                    1.
                };
                let reduced = price - u[r] - v[k];
                if reduced < best[k] {
                    best[k] = reduced;
                    prev[k] = j;
                }
                if best[k] < delta {
                    delta = best[k];
                    next = k;
                }
            }
            for k in 0..=n {
                if used[k] {
                    u[row[k]] += delta;
                    v[k] -= delta;
                } else {
                    best[k] -= delta;
                }
            }
            j = next;
            if row[j] == 0 {
                break;
            }
        }
        while j != 0 {
            row[j] = row[prev[j]];
            j = prev[j];
        }
    }
    for j in 1..=tracks.len() {
        if row[j] != 0 && costs[row[j] - 1][j - 1] < 1. {
            result[row[j] - 1] = j - 1;
        }
    }
    result
}
