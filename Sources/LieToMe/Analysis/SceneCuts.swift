import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// One instance per serial video stream. Keep only sparse background colors from
/// the last observed layout. No frame, face crop or person descriptor is retained.
final class SceneCuts {
    private typealias Color = SIMD3<UInt8>
    private var previous: [(box: CGRect, colors: [Color])] = []

    private var missedFrame = false

    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, faces: [Detection]) -> Bool {
        // Bridge one missed detection without retaining stale samples through a pause.
        guard !faces.isEmpty else {
            if missedFrame && !previous.isEmpty {
                previous.removeAll()
                return true
            }
            missedFrame = true
            return false
        }
        missedFrame = false
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            previous.removeAll()
            return false
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var boxes: [CGRect] = []
        for detection in faces.prefix(32) {
            let box = detection.box
            guard box.width > 0, box.height > 0, box.width <= 1, box.height <= 1,
                  box.midX.isFinite, box.midY.isFinite else { continue }
            boxes.append(box)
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
                    let (u, v) = rawPosition(x, y, orientation)
                    let col = min(width - 1, Int(u * Double(width)))
                    let row = min(height - 1, Int(v * Double(height)))
                    let p = base.advanced(by: row * stride + col * 4).assumingMemoryBound(to: UInt8.self)
                    colors.append(Color(p[0], p[1], p[2]))
                }
            }
            return colors
        }

        let cut = previous.contains { prior in
            let near = boxes.contains { (box: CGRect) -> Bool in
                let dx = abs(prior.box.midX - box.midX)
                let dy = abs(prior.box.midY - box.midY)
                return dx < prior.box.width * 0.5 && dy < prior.box.height * 0.5
            }
            guard near, prior.colors.count >= 24 else { return false }
            let current = sample(prior.box)
            var changed = 0
            var total = 0
            for (a, b) in zip(prior.colors, current) {
                let distance = abs(Int(a.x) - Int(b.x)) + abs(Int(a.y) - Int(b.y)) + abs(Int(a.z) - Int(b.z))
                total += distance
                if distance > 3 * 40 { changed += 1 }
            }
            // A large change must extend across most of the surrounding region.
            return changed * 5 >= current.count * 3 && total > current.count * 3 * 55
        }
        previous = boxes.map { ($0, sample($0)) }
        return cut
    }

    // Convert upright, top-left-origin coordinates back to encoded BGRA pixels.
    private func rawPosition(_ x: Double, _ y: Double, _ orientation: CGImagePropertyOrientation) -> (Double, Double) {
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
