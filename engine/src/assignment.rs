use super::{Detection, Track, MAX_FACES, MAX_TRACKS, RETENTION};

// A prediction across missed frames has less support than a direct observation.
// Use the same uncertainty margin for a return to the last observed position.
const REACQUISITION_PENALTY: f64 = 0.08;

#[derive(Clone, Copy, Default)]
struct TrackPred {
    x: f64,
    y: f64,
    pred_x: f64,
    pred_y: f64,
    dt: f64,
    max_dist: f64,
    max_dist_sq: f64,
    missed: bool,
}

#[inline(always)]
fn pair_cost_fast(
    b: Detection,
    ref_size: (f64, f64),
    d: Detection,
    dx: f64,
    dy: f64,
    dt: f64,
    max_dist: f64,
    max_dist_sq: f64,
) -> f64 {
    let w = (d.width + b.width) * 0.5;
    let h = (d.height + b.height) * 0.5;
    let adx = dx.abs();
    let ady = dy.abs();
    if adx > max_dist * w || ady > max_dist * h {
        return 2.;
    }
    let rx = dx / w;
    let ry = dy / h;
    let dist_sq = rx * rx + ry * ry;
    if !(dist_sq <= max_dist_sq) {
        return 2.;
    }
    let scale_curr = ((d.width - b.width).abs() / w).max((d.height - b.height).abs() / h);
    let rw = (d.width + ref_size.0) * 0.5;
    let rh = (d.height + ref_size.1) * 0.5;
    let scale_ref = ((d.width - ref_size.0).abs() / rw).max((d.height - ref_size.1).abs() / rh);
    let scale = scale_curr.min(scale_ref);
    if scale > 0.7 {
        return 2.;
    }
    let distance = dist_sq.sqrt();
    let overlap = (w - adx).clamp(0., d.width.min(b.width))
        * (h - ady).clamp(0., d.height.min(b.height));
    let union = b.width * b.height + d.width * d.height - overlap;
    let iou = overlap / union.max(f64::MIN_POSITIVE);
    let norm_dist = distance / (max_dist / 0.8);
    0.45 * norm_dist + 0.32 * (1. - iou) + 0.35 * scale + 0.14 * dt / RETENTION
}

#[inline(always)]
fn cost_prepared(track: &Track, p: &TrackPred, d: Detection, nx: f64, ny: f64) -> f64 {
    let b = track.bounds;
    let predicted = pair_cost_fast(
        b,
        track.ref_size,
        d,
        nx - p.pred_x,
        ny - p.pred_y,
        p.dt,
        p.max_dist,
        p.max_dist_sq,
    );
    if p.dt <= 0.22
        && (!p.missed
            || predicted < 1.
            || (nx - p.x).abs() > b.width * 0.25
            || (ny - p.y).abs() > b.height * 0.25)
    {
        return predicted;
    }
    let stationary = pair_cost_fast(
        b,
        track.ref_size,
        d,
        nx - p.x,
        ny - p.y,
        p.dt,
        p.max_dist,
        p.max_dist_sq,
    );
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
    let num_tracks = tracks.len();
    let num_input = input.len();
    if num_tracks == 0 || num_input == 0 {
        return result;
    }

    // Hoist per-track prediction geometry O(T) instead of repeating O(D*T).
    let mut preds = [TrackPred::default(); MAX_TRACKS];
    for j in 0..num_tracks {
        let track = &tracks[j];
        let (x, y) = track.bounds.center();
        let dt = time - track.seen;
        let horizon = if dt <= 0.22 {
            dt
        } else {
            (0.22 + (dt - 0.22) * 0.45).min(0.36)
        };
        let max_dist = 0.8 + dt.min(0.4);
        preds[j] = TrackPred {
            x,
            y,
            pred_x: x + track.velocity.0 * horizon,
            pred_y: y + track.velocity.1 * horizon,
            dt,
            max_dist,
            max_dist_sq: max_dist * max_dist,
            missed: previous_time.is_some_and(|last| track.seen < last),
        };
    }

    // First pass: find feasible edges (< 1.0) without zeroing a 16 KiB stack matrix.
    // Most detections have 0 or 1 feasible track; commit isolated 1-to-1 matches in O(1)
    // and only build a compact sub-matrix if contention occurs.
    let mut row_deg = [0u8; MAX_FACES];
    let mut row_only = [0usize; MAX_FACES];
    let mut col_deg = [0u8; MAX_TRACKS];
    let mut det_center = [(0.0f64, 0.0f64); MAX_FACES];
    let mut any_feasible = false;
    for (i, &d) in input.iter().enumerate() {
        if !d.valid_box() {
            continue;
        }
        let (nx, ny) = d.center();
        det_center[i] = (nx, ny);
        for j in 0..num_tracks {
            let p = &preds[j];
            let mut price = cost_prepared(&tracks[j], p, d, nx, ny);
            if p.missed && price < 1. {
                price += REACQUISITION_PENALTY * (1. - price);
            }
            if price < 1. {
                row_deg[i] = row_deg[i].saturating_add(1);
                row_only[i] = j;
                col_deg[j] = col_deg[j].saturating_add(1);
                any_feasible = true;
            }
        }
    }
    if !any_feasible {
        return result;
    }

    let mut sub_rows = [0usize; MAX_FACES];
    let mut sub_r = 0usize;
    let mut col_in_sub = [false; MAX_TRACKS];
    for i in 0..num_input {
        let deg = row_deg[i];
        if deg == 0 {
            continue;
        }
        if deg == 1 {
            let j = row_only[i];
            if col_deg[j] == 1 {
                result[i] = j;
                continue;
            }
        }
        sub_rows[sub_r] = i;
        sub_r += 1;
    }
    if sub_r == 0 {
        return result;
    }

    // Contention case (rare: crossings / occlusions): compute compact cost table.
    let mut sub_costs = [[2.0f64; MAX_TRACKS]; MAX_FACES];
    for sr in 0..sub_r {
        let i = sub_rows[sr];
        let d = input[i];
        let (nx, ny) = det_center[i];
        for j in 0..num_tracks {
            let p = &preds[j];
            let mut price = cost_prepared(&tracks[j], p, d, nx, ny);
            if p.missed && price < 1. {
                price += REACQUISITION_PENALTY * (1. - price);
            }
            if price < 1. {
                sub_costs[sr][j] = price;
                col_in_sub[j] = true;
            }
        }
    }
    let mut sub_cols = [0usize; MAX_TRACKS];
    let mut sub_c = 0usize;
    for j in 0..num_tracks {
        if col_in_sub[j] {
            sub_cols[sub_c] = j;
            sub_c += 1;
        }
    }

    let n = sub_c + sub_r;
    let mut u = [0.; MAX_FACES + 1];
    let mut v = [0.; COLS];
    let mut row = [0; COLS];
    let mut prev = [0; COLS];
    for i in 1..=sub_r {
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
                let price = if k <= sub_c {
                    sub_costs[r - 1][sub_cols[k - 1]]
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
    for j in 1..=sub_c {
        if row[j] != 0 {
            let sr = row[j] - 1;
            let orig_c = sub_cols[j - 1];
            if sub_costs[sr][orig_c] < 1. {
                result[sub_rows[sr]] = orig_c;
            }
        }
    }
    result
}
