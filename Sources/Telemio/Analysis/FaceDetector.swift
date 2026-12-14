import CoreImage
import CoreML
import Vision

/// Use one instance per serial analysis stream. A single request finds all faces in the frame.
final class FaceDetector {
    enum ComputePreference: String, Codable, CaseIterable, Sendable {
        case automatic, neuralEngine, gpu, cpu
    }

    private let landmarksPreference: ComputePreference
    private let rectanglesPreference: ComputePreference
    private lazy var request: VNDetectFaceLandmarksRequest = {
        let req = VNDetectFaceLandmarksRequest()
        req.revision = VNDetectFaceLandmarksRequestRevision3
        req.constellation = .constellation76Points
        if !boxesOnly, let device = Self.preferredComputeDevice(landmarksPreference, for: req) {
            req.setComputeDevice(device, for: .main)
        }
        return req
    }()
    private lazy var rectanglesRequest: VNDetectFaceRectanglesRequest = {
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        if !boxesOnly, let device = Self.preferredComputeDevice(rectanglesPreference, for: req) {
            req.setComputeDevice(device, for: .main)
        }
        return req
    }()
    // The 76-point pass may omit pitch on Mac. Keep the existing landmark
    // coordinates and use a second, same-image pose request for missing angles.
    private lazy var poseRequest: VNDetectFaceRectanglesRequest = {
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        if let device = Self.preferredComputeDevice(landmarksPreference, for: req) {
            req.setComputeDevice(device, for: .main)
        }
        return req
    }()
    private lazy var coreML: CoreMLFaceEngine? = {
        guard !boxesOnly else { return nil }
        return CoreMLFaceEngine(computeUnits: CoreMLFaceEngine.computeUnits(for: landmarksPreference))
    }()
    private lazy var software = SoftwareFaceBoxes()
    let boxesOnly: Bool

    struct LandmarkPassResult {
        let detections: [Detection]
        let minLandmarkConfidence: Double
        let maxCentroidOffset: Double
        let hasIncompleteLandmarks: Bool
        let faceConfidences: [Double]
        let faceCentroids: [CGPoint]

        init(detections: [Detection], minLandmarkConfidence: Double, maxCentroidOffset: Double,
             hasIncompleteLandmarks: Bool, faceConfidences: [Double] = [], faceCentroids: [CGPoint] = []) {
            self.detections = detections
            self.minLandmarkConfidence = minLandmarkConfidence
            self.maxCentroidOffset = maxCentroidOffset
            self.hasIncompleteLandmarks = hasIncompleteLandmarks
            self.faceConfidences = faceConfidences
            self.faceCentroids = faceCentroids
        }
    }

    // Vision can require an IOSurface even for a CPU-only request. Probe once per
    // process, so a restricted host can still run the separate face-box pass.
    static let supportsSurfaces: Bool = {
        var buffer: CVPixelBuffer?
        let keys = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as NSDictionary]
        return CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA,
                                   keys as CFDictionary, &buffer) == kCVReturnSuccess
    }()

    static func preferredComputeDevice(_ preference: ComputePreference, for request: VNRequest) -> MLComputeDevice? {
        guard preference != .automatic,
              let devices = try? request.supportedComputeStageDevices[.main] else { return nil }
        return devices.first { device in
            switch (preference, device) {
            case (.neuralEngine, .neuralEngine): return true
            case (.gpu, .gpu), (.cpu, .cpu): return true
            default: return false
            }
        }
    }

    /// A preference is only a request to Vision. It cannot measure utilization.
    static func preferredNeuralEngine(for request: VNRequest) -> MLComputeDevice? {
        preferredComputeDevice(.neuralEngine, for: request)
    }

    init(boxesOnly: Bool = !FaceDetector.supportsSurfaces,
         preferNeuralEngine: Bool = true,
         rectanglesPreference: ComputePreference? = nil, landmarksPreference: ComputePreference? = nil) {
        self.boxesOnly = boxesOnly
        let defaultPref: ComputePreference = preferNeuralEngine ? .neuralEngine : .automatic
        self.landmarksPreference = landmarksPreference ?? defaultPref
        self.rectanglesPreference = rectanglesPreference ?? defaultPref
    }

    static func orientedSize(of buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CGSize {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            return CGSize(width: height, height: width)
        default:
            return CGSize(width: width, height: height)
        }
    }

    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [Detection] {
        if boxesOnly { return try software.detect(buffer, orientation: orientation) }
        if let engine = coreML, let faces = try? engine.detect(buffer, orientation: orientation) {
            return faces
        }
        let size = Self.orientedSize(of: buffer, orientation: orientation)
        return try detect(size: size) { VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation) }
    }

    func detect(_ image: CGImage) throws -> [Detection] {
        if boxesOnly { return try software.detect(image, orientation: .up) }
        if let engine = coreML, let faces = try? engine.detect(image) {
            return faces
        }
        return try detect(size: CGSize(width: image.width, height: image.height)) {
            VNImageRequestHandler(cgImage: image)
        }
    }

    /// Stage 1: runs revision-3 face rectangle detection, returning clean observations
    /// (landmarks == nil) with native pitch, yaw, and roll so Stage 2 avoids a redundant pose pass.
    func detectRectangles(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> [VNFaceObservation] {
        guard !boxesOnly else { return [] }
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation)
        try handler.perform([rectanglesRequest])
        return rectanglesRequest.results ?? []
    }

    /// Stage 2: runs full-resolution 76-point landmark inference on pre-localized clean
    /// face observations, returning exact Telemio detections plus drift/confidence guards.
    func detectLandmarks(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                         faces: [VNFaceObservation]) throws -> LandmarkPassResult {
        guard !boxesOnly else {
            let detections = try software.detect(buffer, orientation: orientation)
            return LandmarkPassResult(detections: detections, minLandmarkConfidence: 1,
                                      maxCentroidOffset: 0, hasIncompleteLandmarks: false,
                                      faceConfidences: [], faceCentroids: [])
        }
        guard !faces.isEmpty else {
            return LandmarkPassResult(detections: [], minLandmarkConfidence: 1,
                                      maxCentroidOffset: 0, hasIncompleteLandmarks: false,
                                      faceConfidences: [], faceCentroids: [])
        }
        request.inputFaceObservations = faces
        defer { request.inputFaceObservations = nil }
        let size = Self.orientedSize(of: buffer, orientation: orientation)
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation)
        try handler.perform([request])
        let results = request.results ?? []
        var minConfidence = 1.0
        var maxOffset = 0.0
        var incomplete = results.count != faces.count
        var faceConfidences: [Double] = []
        var faceCentroids: [CGPoint] = []
        faceConfidences.reserveCapacity(results.count)
        faceCentroids.reserveCapacity(results.count)
        for obs in results {
            let lmConf = Double(obs.landmarks?.confidence ?? 0)
            minConfidence = min(minConfidence, lmConf)
            faceConfidences.append(lmConf)
            if let pts = obs.landmarks?.allPoints?.normalizedPoints, !pts.isEmpty {
                var sx = 0.0, sy = 0.0
                for p in pts {
                    sx += Double(p.x)
                    sy += Double(p.y)
                }
                let cx = sx / Double(pts.count)
                let cy = sy / Double(pts.count)
                faceCentroids.append(CGPoint(x: cx, y: cy))
                let offset = max(abs(cx - 0.5), abs(cy - 0.45))
                maxOffset = max(maxOffset, offset)
            } else {
                faceCentroids.append(CGPoint(x: 0.5, y: 0.45))
                incomplete = true
            }
        }
        let detections = withHeadPitch(extractDetections(results, size: size), on: handler)
        if detections.count != results.count { incomplete = true }
        return LandmarkPassResult(detections: detections, minLandmarkConfidence: minConfidence,
                                  maxCentroidOffset: maxOffset, hasIncompleteLandmarks: incomplete,
                                  faceConfidences: faceConfidences, faceCentroids: faceCentroids)
    }

    private func detect(size: CGSize, makeHandler: () -> VNImageRequestHandler) throws -> [Detection] {
        let handler = makeHandler()
        try handler.perform([rectanglesRequest])
        let faces = rectanglesRequest.results ?? []
        guard !faces.isEmpty else { return [] }
        request.inputFaceObservations = faces
        defer { request.inputFaceObservations = nil }
        try handler.perform([request])
        // Automatic landmark localization can leave a pitch-less rectangle
        // result on its handler. Use a fresh handler for the revision-3 pass
        // on the same image, only when pitch is missing.
        return withHeadPitch(extractDetections(request.results ?? [], size: size), on: makeHandler())
    }

    private func withHeadPitch(_ input: [Detection], on handler: @autoclosure () -> VNImageRequestHandler) -> [Detection] {
        guard input.contains(where: { $0.geometry != nil && $0.geometry?.pitch == nil }) else { return input }
        do { try handler().perform([poseRequest]) } catch { return input }
        guard let results = poseRequest.results, !results.isEmpty else { return input }
        let boxes = results.map { face in
            let b = face.boundingBox
            return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
        }
        let pairs = FacePoseJoin.matches(landmarks: input.map(\.box), poses: boxes)
        var output = input
        for (i, j) in pairs where output[i].geometry?.pitch == nil {
            guard results[j].confidence >= 0.5, let pitch = results[j].pitch?.doubleValue,
                  pitch.isFinite, abs(pitch) <= .pi / 2 else { continue }
            output[i].geometry?.pitch = pitch * 180 / .pi
        }
        return output
    }

    private func extractDetections(_ observations: [VNFaceObservation], size: CGSize) -> [Detection] {
        observations.compactMap { face in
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
                             geometry: quality >= 0.5 ? metrics.geometry : nil,
                             coarseTilt: quality >= 0.5 ? TiltWindow.EyeLine(left:pixels(landmarks?.leftEye),
                                right:pixels(landmarks?.rightEye),faceWidth:box.width*size.width) : nil)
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
        // Vision supplies upward-positive pixel coordinates. Correct for
        // roll and eye order before comparing both corners to the lip center.
        if distance >= 48, outerLips.count >= 8, let width = geometry.lipWidth, width >= 0.3 {
            let contour = outerLips.map(project)
            if let l = contour.min(by: { $0.x < $1.x }), let r = contour.max(by: { $0.x < $1.x }) {
                let centerX = (l.x + r.x) * 0.5
                let middle = contour.filter { abs($0.x - centerX) < width * 0.23 }
                if middle.count >= 2, let low = middle.map(\.y).min(), let high = middle.map(\.y).max() {
                    let mid = (high + low) * 0.5
                    let sign = dx < 0 ? -1.0 : 1.0
                    geometry.cornerLift = min((l.y - mid) * sign, (r.y - mid) * sign)
                }
            }
        }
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

/// A separate, current-frame observation can supply an angle, never an identity.
/// Any competing rectangle or badly clipped face leaves pitch unassigned.
enum FacePoseJoin {
    private static let maxFaces = 64
    private static let minMatchIoU: CGFloat = 0.7
    private static let maxCompetingIoU: CGFloat = 0.45

    static func matches(landmarks: [CGRect], poses: [CGRect]) -> [Int:Int] {
        guard (1...maxFaces).contains(landmarks.count), (1...maxFaces).contains(poses.count) else { return [:] }
        func valid(_ b: CGRect) -> Bool {
            let x = b.origin.x, y = b.origin.y, w = b.size.width, h = b.size.height
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0, w * h > 0 else { return false }
            return x >= 0 && y >= 0 && x + w <= 1 && y + h <= 1
        }
        var candidates = [Int:Int]()
        var rows = Array(repeating:0,count:landmarks.count)
        var columns = Array(repeating:0,count:poses.count)
        for (i,a) in landmarks.enumerated() where valid(a) {
            for (j,b) in poses.enumerated() where valid(b) {
                let iou = FocusedAnalysis.overlap(a,b)
                if iou >= maxCompetingIoU {
                    rows[i] += 1
                    columns[j] += 1
                    if iou >= minMatchIoU { candidates[i] = j }
                }
            }
        }
        return candidates.filter { rows[$0.key] == 1 && columns[$0.value] == 1 }
    }
}
