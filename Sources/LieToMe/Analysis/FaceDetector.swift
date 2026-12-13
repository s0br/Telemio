import CoreImage
import Vision

/// Use one instance per serial analysis stream. A single request finds all faces in the frame.
final class FaceDetector {
    private let request = VNDetectFaceLandmarksRequest()
    private lazy var software = SoftwareFaceBoxes()
    let boxesOnly: Bool

    // Vision can require an IOSurface even for a CPU-only request. Probe once per
    // process, so a restricted host can still run the separate face-box pass.
    static let supportsSurfaces: Bool = {
        var buffer: CVPixelBuffer?
        let keys = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary]
        return CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA,
                                   keys as CFDictionary, &buffer) == kCVReturnSuccess
    }()

    init(boxesOnly: Bool = !FaceDetector.supportsSurfaces) {
        self.boxesOnly = boxesOnly
        request.revision = VNDetectFaceLandmarksRequestRevision3
        request.constellation = .constellation76Points
    }

    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [Detection] {
        if boxesOnly { return try software.detect(buffer, orientation: orientation) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let size: CGSize
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            size = CGSize(width: height, height: width)
        default:
            size = CGSize(width: width, height: height)
        }
        return try detect(VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation), size: size)
    }

    func detect(_ image: CGImage) throws -> [Detection] {
        if boxesOnly { return try software.detect(image, orientation: .up) }
        return try detect(VNImageRequestHandler(cgImage: image), size: CGSize(width: image.width, height: image.height))
    }

    private func detect(_ handler: VNImageRequestHandler, size: CGSize) throws -> [Detection] {
        try handler.perform([request])
        return (request.results ?? []).compactMap { face in
            let landmarks = face.landmarks
            let rect = face.boundingBox
            let box = CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !box.isEmpty else { return nil }

            // Vision coordinates are bottom-left and relative to the original, unclipped box.
            func pixels(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                region?.pointsInImage(imageSize: size) ?? []
            }
            let points = pixels(landmarks?.allPoints).compactMap { p -> CGPoint? in
                let point = CGPoint(x: p.x / size.width, y: 1 - p.y / size.height)
                guard (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
                return point
            }
            var metrics = FaceMeasurements(
                leftEye: pixels(landmarks?.leftEye), rightEye: pixels(landmarks?.rightEye),
                leftBrow: pixels(landmarks?.leftEyebrow), rightBrow: pixels(landmarks?.rightEyebrow),
                innerLips: pixels(landmarks?.innerLips), outerLips: pixels(landmarks?.outerLips),
                leftPupil: pixels(landmarks?.leftPupil).first, rightPupil: pixels(landmarks?.rightPupil).first
            )
            func degrees(_ angle: NSNumber?) -> Double? {
                guard let v = angle?.doubleValue, v.isFinite, abs(v) <= .pi else { return nil }
                return v * 180 / .pi
            }
            metrics.geometry.yaw = degrees(face.yaw)
            metrics.geometry.pitch = degrees(face.pitch)
            metrics.geometry.roll = degrees(face.roll)
            let quality = metrics.quality(confidence: Double(min(face.confidence, landmarks?.confidence ?? 0)),
                                          yaw: face.yaw?.doubleValue ?? 0, pitch: face.pitch?.doubleValue ?? 0)
            return Detection(box: box, points: points, quality: quality,
                             brow: metrics.brow, eye: metrics.eye, mouth: metrics.mouth,
                             geometry: quality >= 0.5 ? metrics.geometry : nil)
        }
    }
}

/// Coordinates must be in pixels so non-square frames preserve angles and distances.
struct FaceMeasurements {
    private(set) var brow = Double.nan
    private(set) var eye = Double.nan
    private(set) var mouth = Double.nan
    var geometry = FaceGeometry()
    private var interocular = 0.0

    init(leftEye: [CGPoint], rightEye: [CGPoint], leftBrow: [CGPoint], rightBrow: [CGPoint],
         innerLips: [CGPoint], outerLips: [CGPoint] = [], leftPupil: CGPoint? = nil, rightPupil: CGPoint? = nil) {
        func center(_ points: [CGPoint]) -> CGPoint {
            let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
            return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
        }

        guard leftEye.count >= 4, rightEye.count >= 4 else { return }
        let left = center(leftEye)
        let right = center(rightEye)
        let dx = right.x - left.x
        let dy = right.y - left.y
        let distance = hypot(dx, dy)
        guard distance.isFinite, distance >= 1 else { return }
        interocular = distance

        // Project onto the eye line and its perpendicular, in units of eye separation.
        func project(_ p: CGPoint) -> CGPoint {
            let x = (p.x - left.x) / distance
            let y = (p.y - left.y) / distance
            return CGPoint(x: (x * dx + y * dy) / distance, y: (y * dx - x * dy) / distance)
        }

        // Area / width gives the mean gap of a closed contour. A curved but closed
        // mouth has zero area even if its corners are raised.
        func aperture(_ contour: [CGPoint]) -> Double {
            guard contour.count >= 4, let last = contour.last else { return .nan }
            var previous = project(last)
            var low = previous.x
            var high = low
            var twiceArea = 0.0
            for point in contour {
                let p = project(point)
                low = min(low, p.x)
                high = max(high, p.x)
                twiceArea += previous.x * p.y - p.x * previous.y
                previous = p
            }
            guard high > low, twiceArea.isFinite else { return .nan }
            return abs(twiceArea) / (2 * (high - low))
        }

        if leftBrow.count >= 2, rightBrow.count >= 2 {
            let a = abs(project(center(leftBrow)).y)
            let b = abs(project(center(rightBrow)).y)
            let gap = (a + b) / 2
            if gap.isFinite { brow = gap }
            if a.isFinite { geometry.leftBrow = a }
            if b.isFinite { geometry.rightBrow = b }
        }
        let a = aperture(leftEye), b = aperture(rightEye)
        if a.isFinite { geometry.leftEye = a }
        if b.isFinite { geometry.rightEye = b }
        eye = (a + b) / 2
        mouth = aperture(innerLips)

        func width(_ points: [CGPoint]) -> Double? {
            guard points.count >= 4 else { return nil }
            var low = Double.infinity, high = -Double.infinity
            for point in points {
                let x = project(point).x
                guard x.isFinite else { return nil }
                low = min(x, low)
                high = max(x, high)
            }
            return high > low && high - low <= 2 ? high - low : nil
        }
        geometry.lipWidth = width(outerLips)
        let height = aperture(outerLips)
        if height.isFinite, height <= 1 { geometry.lipHeight = height }

        // Pupil location is an image-space proxy only. Reject too few pixels,
        // closed eyes, pupil estimates outside the eye, and binocular disagreement.
        if let lp = leftPupil, let rp = rightPupil,
           a > 0.035, b > 0.035, let lw = width(leftEye), let rw = width(rightEye),
           min(lw, rw) * distance >= 16 {
            let p = project(lp), q = project(rp)
            let l = p.x / lw, r = (q.x - 1) / rw
            if abs(l) <= 0.46, abs(r) <= 0.46, abs(l - r) <= 0.20,
               abs(p.y) <= a, abs(q.y) <= b {
                geometry.pupilOffset = (l + r) * 0.5 * (dx < 0 ? -1 : 1)
            }
        }
    }

    // Heuristic measurement quality. Confidence degrades with foreshortening and
    // small faces, where a one-pixel error represents a large change in aperture.
    func quality(confidence: Double, yaw: Double, pitch: Double) -> Double {
        let coverage = Double([brow, eye, mouth].filter(\.isFinite).count) / 3
        let pose = max(0, cos(yaw)) * max(0, cos(pitch))
        let score = confidence * min(interocular / 48, 1) * pose * coverage
        return score.isFinite ? min(1, max(0, score)) : 0
    }
}
