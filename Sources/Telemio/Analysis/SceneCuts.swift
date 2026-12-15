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
    private var nextPrevious: [Int: History] = [:]
    private var pending: [Patch] = []
    private var colorPool: [[Color]] = []
    private var validScratch: [Detection] = []
    private var nearbyScratch: [Detection] = []
    private var last = -Double.infinity
    private var orientation: CGImagePropertyOrientation?

    /// Evaluate old tile locations before assignment. Only a track whose
    /// continuity was lost should be excluded from assignment in this frame.
    func inspect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                 faces: [Detection], at time: Double) -> Change {
        guard time.isFinite, time >= 0, time > last else { return Change() }
        if faces.isEmpty {
            return inspectLocked(nil, orientation: orientation, faces: faces, at: time)
        }
        let sampler = PixelBufferSampler(buffer)
        return inspectLocked(sampler, orientation: orientation, faces: faces, at: time)
    }

    func inspect(_ sampler: PixelBufferSampler?, orientation: CGImagePropertyOrientation,
                 faces: [Detection], at time: Double) -> Change {
        guard time.isFinite, time >= 0, time > last else { return Change() }
        return inspectLocked(sampler, orientation: orientation, faces: faces, at: time)
    }

    private func inspectLocked(_ sampler: PixelBufferSampler?, orientation: CGImagePropertyOrientation,
                               faces: [Detection], at time: Double) -> Change {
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
        guard let sampler else {
            previous.removeAll()
            return Change(global: .unavailable)
        }
        validScratch.removeAll(keepingCapacity: true)
        for face in faces.prefix(32) {
            let box = face.box
            if box.width > 0 && box.height > 0 && box.width <= 1 && box.height <= 1 &&
                box.midX.isFinite && box.midY.isFinite {
                validScratch.append(face)
            }
        }
        let valid = validScratch
        for face in valid {
            var colors = colorPool.popLast() ?? []
            sampler.sampleSceneRing(box: face.box, orientation: orientation, into: &colors)
            pending.append(Patch(box: face.box, colors: colors))
        }
        if change.global != nil { previous.removeAll(keepingCapacity: true); return change }
        for (id, history) in previous {
            let absence = time - history.seen
            if absence > 0.4 + 1e-9 || (history.missed && absence > Self.missingRetention + 1e-9) {
                change.retired[id] = .missing
                continue
            }
            let prior = history.patch
            nearbyScratch.removeAll(keepingCapacity: true)
            let halfW = prior.box.width * 0.5
            let halfH = prior.box.height * 0.5
            for face in valid {
                if abs(prior.box.midX - face.box.midX) < halfW &&
                    abs(prior.box.midY - face.box.midY) < halfH {
                    nearbyScratch.append(face)
                }
            }
            let nearby = nearbyScratch
            if nearby.isEmpty && expired(history) {
                change.retired[id] = .missing
                continue
            }
            if nearby.count == 1, let face = nearby.first {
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
                if face.quality < 0.5, let good = history.good, time - good > 0.4 + 1e-9,
                   history.missed || FocusedAnalysis.overlap(prior.box, face.box) < 0.55 {
                    change.retired[id] = .lowSignal
                    continue
                }
            }
            if nearby.count > 1, nearby.contains(where: { a in
                var matches = 0
                for b in nearby {
                    if abs(a.box.midX - b.box.midX) < prior.box.width * 0.03 &&
                        abs(a.box.midY - b.box.midY) < prior.box.height * 0.03 {
                        matches += 1
                        if matches > 1 { return true }
                    }
                }
                return false
            }) {
                change.retired[id] = .ambiguous
                continue
            }
            guard prior.colors.count >= 24 else { continue }
            if sampler.sceneRingChanged(box: prior.box, orientation: orientation, prior: prior.colors) {
                change.retired[id] = .tileChanged
            }
        }
        if !previous.isEmpty, change.retired.count == previous.count,
           change.retired.values.allSatisfy({ $0 == .tileChanged }) {
            change = Change(global: .sceneChanged)
            previous.removeAll(keepingCapacity: true)
        } else {
            for id in change.retired.keys { previous[id] = nil }
        }
        return change
    }

    /// Record the IDs actually assigned by Rust. Detection array order can
    /// change on every callback and rejected boxes have no track ID.
    func remember(_ frame: AnalysisFrame) {
        guard last == frame.time else { return }
        nextPrevious.removeAll(keepingCapacity: true)
        for face in frame.faces {
            guard let patch = pending.first(where: { $0.box == face.box }) else { continue }
            let good = face.quality >= 0.5 ? frame.time : previous[face.id]?.good
            nextPrevious[face.id] = History(patch: patch, seen: frame.time, good: good)
        }
        for (id, var held) in previous {
            if nextPrevious[id] == nil {
                held.missed = true
                nextPrevious[id] = held
            } else if colorPool.count < 32 {
                colorPool.append(held.patch.colors)
            }
        }
        swap(&previous, &nextPrevious)
        nextPrevious.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
    }

    // Convert upright, top-left-origin coordinates back to encoded pixel coordinates.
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
