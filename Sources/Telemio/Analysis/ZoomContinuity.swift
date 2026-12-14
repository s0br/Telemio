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
        let pixels: [SIMD3<Int32>]
        let contrast: Double

        init(_ pixels: [SIMD3<Int32>]) {
            self.pixels = pixels
            var total = 0, squares = 0
            for p in pixels {
                let y = Int((p.x + p.y * 2 + p.z) / 4)
                total += y
                squares += y*y
            }
            let mean = Double(total) / Double(pixels.count)
            contrast = sqrt(max(0, Double(squares) / Double(pixels.count) - mean*mean))
        }

        // Central texture must agree independently of a static background.
        func error(_ other: Patch) -> Double {
            var all = 0, center = 0
            for i in pixels.indices {
                let v = pixels[i] &- other.pixels[i]
                let diff = Int(abs(v.x) + abs(v.y) + abs(v.z))
                all += diff
                if (2..<10).contains(i % 12), (2..<10).contains(i / 12) { center += diff }
            }
            return max(Double(all) / 432, Double(center) / 192)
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
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            locks.removeAll()
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { locks.removeAll(); return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        let size = FaceDetector.orientedSize(of:buffer, orientation:orientation)
        let unit = CGRect(x:0,y:0,width:1,height:1)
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
                    let ptr = base.advanced(by:(line-1)*row+(col-1)*4).assumingMemoryBound(to:UInt8.self)
                    // Low-pass the grid so compression and subpixel shifts on
                    // high-contrast edges do not look like a cut.
                    var rgb = SIMD3<Int32>.zero
                    for offset in [0,8,2*row,2*row+8] {
                        rgb &+= .init(Int32(ptr[offset]),Int32(ptr[offset+1]),Int32(ptr[offset+2]))
                    }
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
