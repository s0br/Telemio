use super::{Detection, Track, MAX_FACES, MAX_TRACKS, RETENTION};

fn cost(track: &Track, d: Detection, time: f64) -> f64 {
    if !d.valid_box() {
        return 2.;
    }
    let b = track.bounds;
    let dt = time - track.seen;
    let (x, y) = b.center();
    let (nx, ny) = d.center();
    let dx = nx - x - track.velocity.0 * dt.min(0.22);
    let dy = ny - y - track.velocity.1 * dt.min(0.22);
    let w = (d.width + b.width) * 0.5;
    let h = (d.height + b.height) * 0.5;
    let scale = ((d.width - b.width).abs() / w).max((d.height - b.height).abs() / h);
    let distance = (dx / w).hypot(dy / h);
    if scale > 0.7 || distance > 0.8 + dt.min(0.4) || !distance.is_finite() {
        return 2.;
    }
    let overlap = (w - dx.abs()).clamp(0., d.width.min(b.width))
        * (h - dy.abs()).clamp(0., d.height.min(b.height));
    let union = b.width * b.height + d.width * d.height - overlap;
    let iou = overlap / union.max(f64::MIN_POSITIVE);
    0.48 * distance + 0.36 * (1. - iou) + 0.35 * scale + 0.18 * dt / RETENTION
}

// Rectangular Hungarian assignment. Every detection can choose a new identity
// at cost 1. Solve all pairings together so detection order cannot steal a match.
pub(super) fn match_boxes(tracks: &[Track], input: &[Detection], time: f64) -> [usize; MAX_FACES] {
    const COLS: usize = MAX_TRACKS + MAX_FACES + 1;
    let mut result = [usize::MAX; MAX_FACES];
    if tracks.is_empty() || input.is_empty() {
        return result;
    }
    let n = tracks.len() + input.len();
    let mut costs = [[1.; MAX_TRACKS]; MAX_FACES];
    for (i, &d) in input.iter().enumerate() {
        for (j, track) in tracks.iter().enumerate() {
            costs[i][j] = cost(track, d, time);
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
