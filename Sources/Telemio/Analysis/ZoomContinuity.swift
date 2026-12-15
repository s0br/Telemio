import CoreVideo
import Foundation
import ImageIO

/// The face detector can lose a perfectly visible tile, e.g. when the top of
/// a head is clipped. These rectangles are for framing only. They can never
/// become face observations, actor assignments, or evidence on the timeline.
struct ZoomRegion: Codable, Sendable {
    let track: Int
    let box: CGRect
    let measuredAt: Double
    /// An independently numbered detection, never a replacement identity.
    var separateDetection: Int? = nil
}

/// Sparse block matching on consecutive decoded frames. A visual lock has
/// to survive *every* intervening frame, both against the previous pixels
/// and a fixed anchor. We never search other tiles or reassign detector IDs.
/// Only geometry goes into the private frame store. Forget pixels on loss.
final class ZoomContinuity {
    private struct Patch {
        // Single contiguous 27-vec SIMD16<Int16> block: outer (15 vecs = 240 ch)
        // followed by central 8x8 (12 vecs = 192 ch) so SAD runs branch-free in NEON
        // with one allocation per patch.
        static let outerVecCount = 15
        static let totalVecCount = 27
        let vecs: [SIMD16<Int16>]
        let contrast: Double

        init(sampler: PixelBufferSampler, box: CGRect, orientation: CGImagePropertyOrientation) {
            var contrastValue = 0.0
            self.vecs = [SIMD16<Int16>](unsafeUninitializedCapacity: Self.totalVecCount) { buf, count in
                let raw = UnsafeMutableRawPointer(buf.baseAddress!).assumingMemoryBound(to: Int16.self)
                contrastValue = sampler.sampleZoomPatch(box: box, orientation: orientation,
                                                        outerPtr: raw,
                                                        centerPtr: raw.advanced(by: Self.outerVecCount * 16))
                count = Self.totalVecCount
            }
            self.contrast = contrastValue
        }

        @inline(__always)
        private static func sad(_ lhs: [SIMD16<Int16>], _ rhs: [SIMD16<Int16>], range: Range<Int>) -> Int {
            var acc = SIMD16<Int16>.zero
            for i in range {
                let d = lhs[i] &- rhs[i]
                acc &+= pointwiseMax(d, 0 &- d)
            }
            var sum = 0
            for lane in 0..<16 { sum += Int(acc[lane]) }
            return sum
        }

        // Central texture must agree independently of a static background.
        func error(_ other: Patch) -> Double {
            let centerDiff = Self.sad(vecs, other.vecs, range: Self.outerVecCount..<Self.totalVecCount)
            let allDiff = centerDiff + Self.sad(vecs, other.vecs, range: 0..<Self.outerVecCount)
            return max(Double(allDiff) / 432, Double(centerDiff) / 192)
        }
    }

    private struct Lock {
        var box: CGRect
        let anchor: Patch
        var previous: Patch
        let measuredAt: Double
        var steps = 0
        var coincident: Int? = nil
        var coincidenceTime = -Double.infinity
    }

    private var locks = [Int: Lock]()
    private var nextLocks = [Int: Lock]()
    private var last: Double?
    private var highID = 0
    private var epoch: UInt64?
    private var orientation: CGImagePropertyOrientation?

    func update(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                frame: AnalysisFrame, change: SceneCuts.Change) -> [ZoomRegion]? {
        let size = FaceDetector.orientedSize(of: buffer, orientation: orientation)
        let sampler = PixelBufferSampler(buffer)
        return update(sampler, orientedSize: size, orientation: orientation, frame: frame, change: change)
    }

    func update(_ sampler: PixelBufferSampler?, orientedSize size: CGSize,
                orientation: CGImagePropertyOrientation,
                frame: AnalysisFrame, change: SceneCuts.Change) -> [ZoomRegion]? {
        let time = frame.time
        guard time.isFinite, time >= 0 else { return nil }
        if self.orientation != orientation || frame.sourceEpoch != epoch || change.global != nil ||
            last.map({ time <= $0 || time - $0 > 0.17 }) == true {
            locks.removeAll(keepingCapacity: true)
            highID = 0
        }
        self.orientation = orientation
        epoch = frame.sourceEpoch
        last = time
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let sampler, sampler.width >= 4, sampler.height >= 4 else {
            locks.removeAll()
            return nil
        }

        @inline(__always)
        func sample(_ box: CGRect) -> Patch? {
            guard unit.contains(box), min(box.width * size.width, box.height * size.height) >= 24 else { return nil }
            return Patch(sampler: sampler, box: box, orientation: orientation)
        }

        nextLocks.removeAll(keepingCapacity: true)
        var regions = [ZoomRegion]()
        var seenLow: UInt64 = 0
        var seenHigh: Set<Int>?
        var maxID = highID
        for face in frame.faces {
            if face.id > maxID { maxID = face.id }
            if face.id >= 1 && face.id <= 64 {
                seenLow |= UInt64(1) << (face.id - 1)
            } else {
                if seenHigh == nil { seenHigh = [] }
                seenHigh!.insert(face.id)
            }
        }
        @inline(__always)
        func hasID(_ id: Int) -> Bool {
            if id >= 1 && id <= 64 { return (seenLow & (UInt64(1) << (id - 1))) != 0 }
            return seenHigh?.contains(id) ?? false
        }
        defer { highID = maxID }

        let faceCount = frame.faces.count
        for i in 0..<faceCount {
            let face = frame.faces[i]
            guard face.id > 0 else { continue }
            var intersects = false
            for j in 0..<faceCount where j != i {
                let other = frame.faces[j]
                if other.id != face.id && other.box.intersects(face.box) {
                    intersects = true
                    break
                }
            }
            guard !intersects, let crop = sample(face.box), crop.contrast >= 12 else { continue }
            nextLocks[face.id] = Lock(box: face.box, anchor: crop, previous: crop, measuredAt: time)
        }

        if !locks.isEmpty {
            var missingIDs: [(Int, Double)] = []
            for (id, lock) in locks where !hasID(id) {
                missingIDs.append((id, lock.measuredAt))
            }
            if !missingIDs.isEmpty {
                missingIDs.sort { $0.1 > $1.1 }
                for (id, _) in missingIDs {
                    guard var track = locks[id] else { continue }
                    guard nextLocks.count < 32, time - track.measuredAt <= 10 else { continue }
                    if let reason = change.retired[id], reason != .missing && reason != .lowSignal { continue }
                    var best: (CGRect, Patch, Double)?
                    let b = track.box
                    for (dx, dy) in [(0, 0), (-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, -1), (-1, 1), (1, 1),
                                     (-2, 0), (2, 0), (0, 2), (0, -2), (-2, -2), (2, -2), (-2, 2), (2, 2)] {
                        let test = b.offsetBy(dx: Double(dx) * b.width / 48, dy: Double(dy) * b.height / 48)
                        guard let patch = sample(test), patch.contrast >= 10 else { continue }
                        let step = track.previous.error(patch)
                        let drift = track.anchor.error(patch)
                        guard step < 18, drift < 32 else { continue }
                        let cost = step + drift * 0.55 + (dx == 0 && dy == 0 ? 0 : 0.65)
                        if best == nil || cost < best!.2 { best = (test, patch, cost) }
                        if cost < 3 { break }
                    }
                    guard let (box, patch, _) = best else { continue }
                    let overlaps = frame.faces.filter { $0.box.intersects(box.union(b)) }
                    guard overlaps.count <= 1 else { continue }
                    if let other = overlaps.first {
                        guard track.steps >= 4, time - track.measuredAt >= 0.2,
                              other.id > highID || (other.id == track.coincident && time - track.coincidenceTime <= 0.200001),
                              FocusedAnalysis.overlap(box, other.box) >= 0.65,
                              track.previous.error(patch) < 12 else { continue }
                        track.coincident = other.id
                        track.coincidenceTime = time
                    } else if let previous = track.coincident, hasID(previous) || time - track.coincidenceTime > 0.200001 {
                        track.coincident = nil
                    }
                    track.steps += 1
                    track.box = box
                    track.previous = patch
                    nextLocks[id] = track
                    regions.append(.init(track: id, box: box, measuredAt: track.measuredAt, separateDetection: overlaps.first?.id))
                }
            }
        }
        swap(&locks, &nextLocks)
        nextLocks.removeAll(keepingCapacity: true)
        return regions.isEmpty ? nil : regions
    }
}

extension TrackPin {
    func zoomOnly(in frame: AnalysisFrame?) -> ZoomRegion? {
        guard let frame, frame.sourceEpoch == epoch,
              let region = frame.zoomRegions?.first(where:{ $0.track == id }),
              region.measuredAt <= frame.time, frame.time - region.measuredAt <= 10,
              !frame.faces.contains(where:{ $0.id == id || ($0.id != region.separateDetection && $0.box.intersects(region.box)) }) else { return nil }
        return region
    }
}

extension AnalysisFrame {
    func zoomHit(_ point:CGPoint) -> Int? {
        guard !faces.contains(where: { $0.box.contains(point) }) else { return nil }
        let hits = (zoomRegions ?? []).filter { $0.box.contains(point) && $0.separateDetection == nil }
        guard let hit = hits.max(by:{ $0.measuredAt < $1.measuredAt }),
              hits.allSatisfy({ FocusedAnalysis.overlap(hit.box,$0.box) >= 0.65 }),
              TrackPin(id:hit.track,epoch:sourceEpoch).zoomOnly(in:self) != nil else { return nil }
        return hit.track
    }
}
