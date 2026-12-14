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
        // Contiguous SIMD16<Int16> blocks split into outer (80 px = 240 ch = 15 vecs)
        // and central 8x8 (64 px = 192 ch = 12 vecs) so SAD runs branch-free in NEON.
        let outer: [SIMD16<Int16>]
        let center: [SIMD16<Int16>]
        let contrast: Double

        init(_ pixels: [SIMD3<Int32>]) {
            var outerCh = [Int16](); outerCh.reserveCapacity(240)
            var centerCh = [Int16](); centerCh.reserveCapacity(192)
            var total = 0, squares = 0
            for (i, p) in pixels.enumerated() {
                let y = Int((p.x + p.y * 2 + p.z) / 4)
                total += y
                squares += y * y
                let bx = Int16(truncatingIfNeeded: p.x)
                let gy = Int16(truncatingIfNeeded: p.y)
                let rz = Int16(truncatingIfNeeded: p.z)
                if (2..<10).contains(i % 12), (2..<10).contains(i / 12) {
                    centerCh.append(bx); centerCh.append(gy); centerCh.append(rz)
                } else {
                    outerCh.append(bx); outerCh.append(gy); outerCh.append(rz)
                }
            }
            self.outer = Self.pack(outerCh)
            self.center = Self.pack(centerCh)
            let mean = Double(total) / Double(pixels.count)
            contrast = sqrt(max(0, Double(squares) / Double(pixels.count) - mean * mean))
        }

        private static func pack(_ values: [Int16]) -> [SIMD16<Int16>] {
            let count = values.count / 16
            var result: [SIMD16<Int16>] = []
            result.reserveCapacity(count)
            values.withUnsafeBufferPointer { buf in
                let raw = UnsafeRawPointer(buf.baseAddress!)
                for k in 0..<count {
                    result.append(raw.loadUnaligned(fromByteOffset: k * 32, as: SIMD16<Int16>.self))
                }
            }
            return result
        }

        @inline(__always)
        private static func sad(_ lhs: [SIMD16<Int16>], _ rhs: [SIMD16<Int16>]) -> Int {
            var acc = SIMD16<Int16>.zero
            for i in lhs.indices {
                let d = lhs[i] &- rhs[i]
                acc &+= pointwiseMax(d, 0 &- d)
            }
            var sum = 0
            for lane in 0..<16 { sum += Int(acc[lane]) }
            return sum
        }

        // Central texture must agree independently of a static background.
        func error(_ other: Patch) -> Double {
            let centerDiff = Self.sad(center, other.center)
            let allDiff = centerDiff + Self.sad(outer, other.outer)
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
    private var last: Double?
    private var highID = 0
    private var epoch: UInt64?
    private var orientation: CGImagePropertyOrientation?

    func update(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                frame: AnalysisFrame, change: SceneCuts.Change) -> [ZoomRegion]? {
        let time = frame.time
        guard time.isFinite, time >= 0 else { return nil }
        if self.orientation != orientation || frame.sourceEpoch != epoch || change.global != nil ||
            last.map({ time <= $0 || time - $0 > 0.17 }) == true {
            locks.removeAll()
            highID = 0
        }
        self.orientation = orientation
        epoch = frame.sourceEpoch
        last = time
        let size = FaceDetector.orientedSize(of:buffer, orientation:orientation)
        let unit = CGRect(x:0,y:0,width:1,height:1)
        let output: [ZoomRegion]?? = PixelBufferSampler.withLocked(buffer) { sampler in
            let w = sampler.width, h = sampler.height
            guard w >= 4, h >= 4 else {
                locks.removeAll()
                return nil
            }
            func sample(_ box: CGRect) -> Patch? {
                guard unit.contains(box), min(box.width*size.width, box.height*size.height) >= 24 else { return nil }
                var pixels = [SIMD3<Int32>]()
                pixels.reserveCapacity(144)
                for j in 0..<12 {
                    let y = box.minY + (Double(j)+0.5)*box.height/12
                    for i in 0..<12 {
                        let x = box.minX + (Double(i)+0.5)*box.width/12
                        let (u,v) = SceneCuts.rawPosition(x,y,orientation)
                        let col = min(w-3,max(1,Int(u*Double(w))))
                        let line = min(h-3,max(1,Int(v*Double(h))))
                        // Low-pass the grid so compression and subpixel shifts on
                        // high-contrast edges do not look like a cut.
                        let a = sampler.bgr(x: col - 1, y: line - 1)
                        let b = sampler.bgr(x: col + 1, y: line - 1)
                        let c = sampler.bgr(x: col - 1, y: line + 1)
                        let d = sampler.bgr(x: col + 1, y: line + 1)
                        let rgb = SIMD3<Int32>(Int32(a.x), Int32(a.y), Int32(a.z))
                            &+ SIMD3<Int32>(Int32(b.x), Int32(b.y), Int32(b.z))
                            &+ SIMD3<Int32>(Int32(c.x), Int32(c.y), Int32(c.z))
                            &+ SIMD3<Int32>(Int32(d.x), Int32(d.y), Int32(d.z))
                        pixels.append(rgb / 4)
                    }
                }
                return Patch(pixels)
            }

            var next = [Int: Lock]()
            var regions = [ZoomRegion]()
            let ids = Set(frame.faces.map(\.id))
            defer { highID = max(highID, ids.max() ?? 0) }
            for face in frame.faces where face.id > 0 {
                guard !frame.faces.contains(where:{ $0.id != face.id && $0.box.intersects(face.box) }),
                      let crop = sample(face.box), crop.contrast >= 12 else { continue }
                next[face.id] = Lock(box:face.box, anchor:crop, previous:crop, measuredAt:time)
            }

            for (id, var track) in locks.sorted(by:{ $0.value.measuredAt > $1.value.measuredAt }) where !ids.contains(id) {
                guard next.count < 32, time - track.measuredAt <= 10 else { continue }
                if let reason = change.retired[id], reason != .missing && reason != .lowSignal { continue }
                // Always follow the old pixels. No search near a new detection,
                // no reset of the reference patch, and no borrowing a new box.
                var best: (CGRect, Patch, Double)?
                let b = track.box
                for (dx,dy) in [(0,0),(-1,0),(1,0),(0,-1),(0,1),(-1,-1),(1,-1),(-1,1),(1,1),
                                (-2,0),(2,0),(0,2),(0,-2),(-2,-2),(2,-2),(-2,2),(2,2)] {
                    let test = b.offsetBy(dx:Double(dx)*b.width/48,dy:Double(dy)*b.height/48)
                    guard let patch = sample(test), patch.contrast >= 10 else { continue }
                    let step = track.previous.error(patch)
                    let drift = track.anchor.error(patch)
                    guard step < 18, drift < 32 else { continue }
                    let cost = step + drift*0.55 + (dx == 0 && dy == 0 ? 0 : 0.65)
                    if best == nil || cost < best!.2 { best = (test,patch,cost) }
                    if cost < 3 { break }
                }
                guard let (box, patch, _) = best else { continue }
                let overlaps = frame.faces.filter { $0.box.intersects(box.union(b)) }
                guard overlaps.count <= 1 else { continue }
                if let other = overlaps.first {
                    // Some detectors assign a fresh number after a dropout even
                    // with continuous motion. Allow framing ONLY across an already
                    // established, uninterrupted visual path. Known entrants,
                    // instantaneous swaps and competing boxes always stop it.
                    guard track.steps >= 4, time - track.measuredAt >= 0.2,
                          other.id > highID || (other.id == track.coincident && time - track.coincidenceTime <= 0.200001),
                          FocusedAnalysis.overlap(box,other.box) >= 0.65,
                          track.previous.error(patch) < 12 else { continue }
                    track.coincident = other.id
                    track.coincidenceTime = time
                } else if let previous = track.coincident, ids.contains(previous) || time - track.coincidenceTime > 0.200001 {
                    // Forget the co-located number once it moves away or expires.
                    // Missing detector frames never interrupt proven pixel motion.
                    track.coincident = nil
                }
                track.steps += 1
                track.box = box
                track.previous = patch
                next[id] = track
                regions.append(.init(track:id,box:box,measuredAt:track.measuredAt,separateDetection:overlaps.first?.id))
            }
            locks = next
            return regions.isEmpty ? nil : regions
        }
        guard let output else {
            locks.removeAll()
            return nil
        }
        return output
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
