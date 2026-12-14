import CoreImage
import Foundation

/// Core Image's low-accuracy detector works on CPU bitmaps without an IOSurface.
/// Require a second detection on the horizontally flipped image to reduce false
/// positives. Track locations and mirrored eye-line estimates only. No aperture readings.
final class SoftwareFaceBoxes {
    private let detector = CIDetector(ofType: CIDetectorTypeFace,
                                      context: CIContext(options: [.useSoftwareRenderer: true]),
                                      options: [CIDetectorAccuracy: CIDetectorAccuracyLow])
    private var continuity = Continuity()

    enum Failure: String, LocalizedError {
        case unavailable = "This Mac could not start the software face detector."
        case bitmap = "Could not prepare a video frame for software detection."
        var errorDescription: String? { rawValue }
    }

    enum Pass { case stream, candidates, corroboration }

    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, pass: Pass = .stream) throws -> [Detection] {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw Failure.bitmap }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: pixels, width: CVPixelBufferGetWidth(buffer),
                                      height: CVPixelBufferGetHeight(buffer), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                          CGImageAlphaInfo.noneSkipFirst.rawValue),
              let image = context.makeImage() else { throw Failure.bitmap }
        return try detect(image, orientation: orientation, video: pass == .stream, corroborate: pass == .corroboration)
    }

    func detect(_ image: CGImage, orientation: CGImagePropertyOrientation, video: Bool = false, corroborate: Bool = false) throws -> [Detection] {
        guard let detector else { throw Failure.unavailable }
        let transform = Self.upright(orientation)
        let size = CGSize(width: image.width, height: image.height).applying(transform)
        // Some CPU-only hosts cannot allocate Core Image's working surfaces
        // at HD resolution and silently produce no candidates. Materialize
        // a bounded bitmap, then retry a smaller scale for close-up faces.
        let edge = max(abs(size.width), abs(size.height))
        let primaryScale = min(1, 960 / edge)

        // Materialize upright bitmaps with Core Graphics. Deferred CI rendering
        // of a rotated pixel buffer also requires an IOSurface on some systems.
        var angles: [(CGRect, Double)] = [], reflected: [(CGRect, Double)] = []
        func locate(scale: CGFloat, mirrored: Bool) throws -> [CGRect] {
            let width = max(1, Int((abs(size.width) * scale).rounded()))
            let height = max(1, Int((abs(size.height) * scale).rounded()))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw Failure.bitmap }
            context.scaleBy(x: CGFloat(width), y: CGFloat(height))
            if mirrored {
                context.translateBy(x: 1, y: 0)
                context.scaleBy(x: -1, y: 1)
            }
            context.concatenate(transform)
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            guard let bitmap = context.makeImage() else { throw Failure.bitmap }
            return detector.features(in: CIImage(cgImage: bitmap)).compactMap { feature in
                let b = feature.bounds
                let rect = CGRect(x: mirrored ? 1 - b.maxX / CGFloat(width) : b.minX / CGFloat(width),
                                  y: 1 - b.maxY / CGFloat(height),
                                  width: b.width / CGFloat(width), height: b.height / CGFloat(height))
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                if let face = feature as? CIFaceFeature, face.hasLeftEyePosition, face.hasRightEyePosition,
                   b.contains(face.leftEyePosition), b.contains(face.rightEyePosition),
                   let slope = TiltWindow.EyeLine.measure(face.leftEyePosition, face.rightEyePosition, faceWidth: b.width) {
                    // Core Image uses a bottom-left origin. Undo reflection too.
                    if mirrored { reflected.append((rect, slope)) } else { angles.append((rect, -slope)) }
                }
                return rect.isEmpty ? nil : rect
            }
        }
        func search(scale: CGFloat) throws -> [Detection] {
            let candidates = try locate(scale: scale, mirrored: false)
            guard !candidates.isEmpty else { return [] }
            let reverse = try locate(scale: scale, mirrored: true)
            return Self.confirmed(candidates, by: reverse, angles: angles, reflected: reflected)
        }
        if corroborate { return try search(scale: primaryScale * 0.75) }
        var result = try search(scale: primaryScale)
        if result.isEmpty && edge > 480 { result = try search(scale: 480 / edge) }
        guard video else { return result }
        let checks = continuity.hasAdditionalBox(in: result) ? try search(scale: primaryScale * 0.75) : []
        return continuity.filter(result, corroboratedBy: checks)
    }

    /// On a stable video layout, a new box next to an existing track can be
    /// the result of moving graphics in the background. Confirm it over several
    /// frames, accepting earlier if a second scale independently agrees.
    struct Continuity {
        private var accepted: [CGRect] = []
        private var pending: [(box: CGRect, frames: Int, corroborated: Int)] = []

        private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
            let common = a.intersection(b)
            return !common.isEmpty && common.width * common.height > 0.45 * max(a.width * a.height, b.width * b.height)
        }

        private func known(_ candidate: Detection) -> Bool {
            accepted.contains { Self.overlaps($0, candidate.box) }
        }

        func hasAdditionalBox(in boxes: [Detection]) -> Bool {
            boxes.count > 1 && boxes.contains(where: known) && boxes.contains { !known($0) }
        }

        mutating func filter(_ boxes: [Detection], corroboratedBy checks: [Detection]) -> [Detection] {
            guard hasAdditionalBox(in: boxes) else {
                accepted = boxes.map(\.box)
                pending = []
                return boxes
            }
            var next: [(box: CGRect, frames: Int, corroborated: Int)] = []
            let output = boxes.filter { candidate in
                if known(candidate) { return true }
                let old = pending.first { Self.overlaps($0.box, candidate.box) }
                let frames = (old?.frames ?? 0) + 1
                let agreed = checks.contains { Self.overlaps($0.box, candidate.box) }
                let corroborated = agreed ? (old?.corroborated ?? 0) + 1 : 0
                if corroborated >= 3 || frames >= 8 { return true }
                next.append((candidate.box, frames, corroborated))
                return false
            }
            accepted = output.map(\.box)
            pending = next
            return output
        }
    }

    static func confirmed(_ boxes: [CGRect], by mirrored: [CGRect], angles: [(CGRect, Double)] = [], reflected: [(CGRect, Double)] = []) -> [Detection] {
        var remaining = mirrored
        return boxes.compactMap { box in
            guard let index = remaining.firstIndex(where: { other in
                let intersection = box.intersection(other)
                let common = intersection.width * intersection.height
                let union = box.width * box.height + other.width * other.height - common
                return !intersection.isEmpty && common >= 0.55 * union
            }) else { return nil }
            let match = remaining.remove(at: index)
            return Detection(box: box, points: [], quality: 0, brow: .nan, eye: .nan, mouth: .nan,
                             coarseTilt: TiltWindow.EyeLine(angles.first { $0.0 == box }?.1, reflected.first { $0.0 == match }?.1))
        }
    }

    /// In the unit square with a bottom-left origin, before scaling to display pixels.
    static func upright(_ orientation: CGImagePropertyOrientation) -> CGAffineTransform {
        switch orientation {
        case .up: .identity
        case .upMirrored: .init(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0)
        case .down: .init(a: -1, b: 0, c: 0, d: -1, tx: 1, ty: 1)
        case .downMirrored: .init(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)
        case .left: .init(a: 0, b: 1, c: -1, d: 0, tx: 1, ty: 0)
        case .leftMirrored: .init(a: 0, b: -1, c: -1, d: 0, tx: 1, ty: 1)
        case .right: .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1)
        case .rightMirrored: .init(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        @unknown default: .identity
        }
    }
}
