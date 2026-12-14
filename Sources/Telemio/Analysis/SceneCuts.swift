import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// One instance per serial video stream. Keep only sparse background colors from
/// the last observed layout. No frame, face crop or person descriptor is retained.
final class SceneCuts {
    enum Reason: String, Codable, CaseIterable, Sendable {
        case tileChanged, sceneChanged, layoutChanged, missing, frameGap, lowSignal, ambiguous, unavailable
    }

    struct Change {
        var global: Reason?
        var retired: [Int: Reason] = [:]
        var changed: Bool { global != nil || !retired.isEmpty }
    }

    private typealias Color = SIMD3<UInt8>
    private struct Patch {
        let box: CGRect
        let colors: [Color]
    }

    private struct History {
        let patch: Patch
        let seen: Double
        let good: Double?
        var missed = false
    }

    private static let missingRetention = 0.20

    private var previous: [Int: History] = [:]
    private var pending: [Patch] = []
    private var last = -Double.infinity
    private var orientation: CGImagePropertyOrientation?

    /// Evaluate old tile locations before assignment. Only a track whose
    /// continuity was lost should be excluded from assignment in this frame.
    func inspect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                 faces: [Detection], at time: Double) -> Change {
        guard time.isFinite, time >= 0, time > last else { return Change() }
        defer { last = time; self.orientation = orientation }
        pending.removeAll(keepingCapacity: true)
        var change = Change()
        if !previous.isEmpty {
            if self.orientation != orientation { change.global = .layoutChanged }
            else if time - last > 0.4 + 1e-9 { change.global = .frameGap }
        }
        func expired(_ history: History) -> Bool {
            (history.missed && time - history.seen >= Self.missingRetention - 1e-9) || time - history.seen > 0.4 + 1e-9
        }
        guard !faces.isEmpty else {
            if change.global == nil && !previous.isEmpty && previous.values.allSatisfy(expired) {
                change.global = .missing
            }
            if change.global != nil {
                previous.removeAll()
            } else {
                for (id, held) in previous where expired(held) { change.retired[id] = .missing }
                for id in change.retired.keys { previous[id] = nil }
            }
            return change
        }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            previous.removeAll()
            return Change(global: .unavailable)
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            previous.removeAll()
            return Change(global: .unavailable)
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let valid = faces.prefix(32).filter { face in
            let box = face.box
            return box.width > 0 && box.height > 0 && box.width <= 1 && box.height <= 1 &&
                box.midX.isFinite && box.midY.isFinite
        }

        // Compare fixed screen coordinates, so a jittering detection does not
        // slide the grid along high-contrast edges. Skip the face box itself.
        func sample(_ box: CGRect) -> [Color] {
            var colors: [Color] = []
            colors.reserveCapacity(108)
            for j in 0..<12 {
                for i in 0..<12 {
                    if (3..<9).contains(i) && (3..<9).contains(j) { continue }
                    let x = box.midX + (Double(i) - 5.5) * box.width / 6
                    let y = box.midY + (Double(j) - 5.5) * box.height / 6
                    guard (0...1).contains(x), (0...1).contains(y) else { continue }
                    let (u, v) = Self.rawPosition(x, y, orientation)
                    let col = min(width - 1, Int(u * Double(width)))
                    let row = min(height - 1, Int(v * Double(height)))
                    let p = base.advanced(by: row * stride + col * 4).assumingMemoryBound(to: UInt8.self)
                    colors.append(Color(p[0], p[1], p[2]))
                }
            }
            return colors
        }

        pending = valid.map { Patch(box: $0.box, colors: sample($0.box)) }
        if change.global != nil { previous.removeAll(); return change }
        for (id, history) in previous {
            // A delayed callback can skip the exact expiry frame. Once the
            // track has missed a detection, a new box in the same tile must
            // not revive it after the grace interval. An uninterrupted but
            // slow stream is still governed by the separate frame-gap rule.
            let absence = time - history.seen
            if absence > 0.4 + 1e-9 || (history.missed && absence > Self.missingRetention + 1e-9) {
                change.retired[id] = .missing
                continue
            }
            let prior = history.patch
            let nearby = valid.filter { face in
                abs(prior.box.midX - face.box.midX) < prior.box.width * 0.5 &&
                abs(prior.box.midY - face.box.midY) < prior.box.height * 0.5
            }
            // Bridge brief detection hiccups on a time-based window (200 ms)
            // when the surrounding tile is stable, instead of retiring after
            // two frames (33-80 ms at 25-60 fps). A shifted face can still match
            // the old track in Rust.
            if nearby.isEmpty && expired(history) {
                change.retired[id] = .missing
                continue
            }
            if nearby.count == 1, let face = nearby.first {
                // A face arriving elsewhere can hide the local loss in the
                // global count. Check contention at the two old positions.
                if previous.contains(where: { other, track in
                    guard id != other, !track.missed else { return false }
                    let b = track.patch.box
                    let dx = abs(face.box.midX - b.midX) / b.width
                    let dy = abs(face.box.midY - b.midY) / b.height
                    let distance = hypot((face.box.midX - prior.box.midX) / prior.box.width,
                                         (face.box.midY - prior.box.midY) / prior.box.height)
                    guard dx < 0.5, dy < 0.5, abs(hypot(dx, dy) - distance) < 0.04 else { return false }
                    return !valid.contains { neighbor in
                        neighbor.box != face.box &&
                            abs(neighbor.box.midX - b.midX) < b.width * 0.5 &&
                            abs(neighbor.box.midY - b.midY) < b.height * 0.5
                    }
                }) {
                    change.retired[id] = .ambiguous
                    continue
                }
                let scale = 0.65...1.55
                if !scale.contains(face.box.width / prior.box.width) || !scale.contains(face.box.height / prior.box.height) {
                    change.retired[id] = .layoutChanged
                    continue
                }
                // A weak reading invalidates calibration in the engine. Keep the
                // spatial ID only with continuous, unambiguous overlapping boxes.
                // The tile-change and assignment checks below still apply.
                if face.quality < 0.5, let good = history.good, time - good > 0.4 + 1e-9,
                   history.missed || FocusedAnalysis.overlap(prior.box, face.box) < 0.55 {
                    change.retired[id] = .lowSignal
                    continue
                }
            }
            // A pair of virtually identical boxes has no defensible order.
            // Keep velocity-based assignment for distinct crossing boxes.
            if nearby.count > 1, nearby.contains(where: { a in
                nearby.filter { b in
                    abs(a.box.midX - b.box.midX) < prior.box.width * 0.03 &&
                    abs(a.box.midY - b.box.midY) < prior.box.height * 0.03
                }.count > 1
            }) {
                change.retired[id] = .ambiguous
                continue
            }
            guard prior.colors.count >= 24 else { continue }
            let current = sample(prior.box)
            var changed = 0
            var total = 0
            for (a, b) in zip(prior.colors, current) {
                let distance = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
                total += distance
                if distance > 3 * 40 { changed += 1 }
            }
            if changed * 5 >= current.count * 3 && total > current.count * 3 * 55 {
                change.retired[id] = .tileChanged
            }
        }
        if !previous.isEmpty, change.retired.count == previous.count,
           change.retired.values.allSatisfy({ $0 == .tileChanged }) {
            change = Change(global: .sceneChanged)
            previous.removeAll()
        } else {
            for id in change.retired.keys { previous[id] = nil }
        }
        return change
    }

    /// Record the IDs actually assigned by Rust. Detection array order can
    /// change on every callback and rejected boxes have no track ID.
    func remember(_ frame: AnalysisFrame) {
        guard last == frame.time else { return }
        var next: [Int: History] = [:]
        for face in frame.faces {
            guard let patch = pending.first(where: { $0.box == face.box }) else { continue }
            let good = face.quality >= 0.5 ? frame.time : previous[face.id]?.good
            next[face.id] = History(patch: patch, seen: frame.time, good: good)
        }
        for (id, var held) in previous where next[id] == nil {
            held.missed = true
            next[id] = held
        }
        previous = next
        pending.removeAll(keepingCapacity: true)
    }

    // Convert upright, top-left-origin coordinates back to encoded BGRA pixels.
    static func rawPosition(_ x: Double, _ y: Double, _ orientation: CGImagePropertyOrientation) -> (Double, Double) {
        switch orientation {
        case .up: (x, y)
        case .upMirrored: (1 - x, y)
        case .down: (1 - x, 1 - y)
        case .downMirrored: (x, 1 - y)
        case .leftMirrored: (y, x)
        case .right: (y, 1 - x)
        case .rightMirrored: (1 - y, 1 - x)
        case .left: (1 - y, x)
        @unknown default: (x, y)
        }
    }
}
