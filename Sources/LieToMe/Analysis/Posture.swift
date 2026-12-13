import Vision

/// A screen-space measurement, not an anatomical angle. The sign is clockwise
/// in the displayed image, so a positive tilt slopes down to the viewer's right.
struct PostureSample: Codable, Sendable {
    enum Joint: String, Codable, Sendable {
        case leftShoulder, rightShoulder, leftElbow, rightElbow, leftWrist, rightWrist
    }

    let time: Double
    let track: Int?
    let shoulderTilt: Double?
    let joints: [Joint: CGPoint]

    static let bones: [(Joint, Joint)] = [
        (.leftShoulder, .rightShoulder),
        (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist)
    ]

    init?(time: Double, track: Int?, joints: [Joint: CGPoint], size: CGSize) {
        guard time.isFinite, time >= 0, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        var valid = joints.filter { (0...1).contains($0.value.x) && (0...1).contains($0.value.y) }
        // Never connect a wrist across a hidden elbow, or float a detached arm.
        for (shoulder, elbow, wrist) in [(Joint.leftShoulder, Joint.leftElbow, Joint.leftWrist),
                                        (.rightShoulder, .rightElbow, .rightWrist)] {
            if valid[shoulder] == nil { valid[elbow] = nil }
            if valid[elbow] == nil { valid[wrist] = nil }
        }
        guard valid.count >= 2 else { return nil }
        if let a = valid[.leftShoulder], let b = valid[.rightShoulder] {
            let (from, to) = a.x < b.x ? (a, b) : (b, a)
            let dx = (to.x - from.x) * size.width
            let dy = (to.y - from.y) * size.height
            // Close to profile, a few pixels of error can dominate the angle.
            shoulderTilt = dx >= 32 ? atan2(dy, dx) * 180 / .pi : nil
        } else {
            shoulderTilt = nil
        }
        self.time = time
        self.track = track
        self.joints = valid
    }
}

/// One instance per serial video stream. Never queues or retains a pixel buffer.
final class PostureDetector {
    private let request = VNDetectHumanBodyPoseRequest()
    private var sampledAt = -Double.infinity
    private var cached: [PostureSample] = []
    private var previousFaces: [Int: CGRect] = [:]

    func reset() {
        sampledAt = -.infinity
        cached = []
        previousFaces = [:]
    }

    func detect(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                at time: Double, faces: [FaceSample]) -> [PostureSample] {
        sample(at: time, faces: faces) {
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let size: CGSize
            switch orientation {
            case .left, .leftMirrored, .right, .rightMirrored:
                size = CGSize(width: height, height: width)
            default:
                size = CGSize(width: width, height: height)
            }
            let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation)
            do { try handler.perform([request]) }
            catch { return [] } // A pose failure must not interrupt facial tracking.
            let bodies = (request.results ?? []).compactMap { observation -> Body? in
                guard let points = try? observation.recognizedPoints(.all) else { return nil }
                func point(_ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                    guard let p = points[name] else { return nil }
                    return Self.upright(p.location, confidence: p.confidence)
                }
                let joints: [PostureSample.Joint: CGPoint?] = [
                    .leftShoulder: point(.leftShoulder), .rightShoulder: point(.rightShoulder),
                    .leftElbow: point(.leftElbow), .rightElbow: point(.rightElbow),
                    .leftWrist: point(.leftWrist), .rightWrist: point(.rightWrist)
                ]
                return Body(nose: point(.nose), joints: joints.compactMapValues { $0 })
            }
            return Self.associate(bodies, faces: faces, at: time, size: size)
        }
    }

    static func upright(_ point: CGPoint, confidence: Float) -> CGPoint? {
        guard (0.5...1).contains(confidence), (0...1).contains(point.x),
              (0...1).contains(point.y) else { return nil }
        return CGPoint(x: point.x, y: 1 - point.y)
    }

    struct Body {
        let nose: CGPoint?
        let joints: [PostureSample.Joint: CGPoint]
    }

    /// Require an unambiguous one-to-one overlap. A valid person without a
    /// visible nose or unique matching face still has an unassigned skeleton.
    static func associate(_ bodies: [Body], faces: [FaceSample], at time: Double, size: CGSize) -> [PostureSample] {
        let candidates = bodies.map { body -> [Int] in
            guard let nose = body.nose else { return [] }
            return faces.compactMap { $0.box.contains(nose) ? $0.id : nil }
        }
        let counts = candidates.joined().reduce(into: [Int: Int]()) { $0[$1, default: 0] += 1 }
        return zip(bodies, candidates).compactMap { body, matches in
            let track = matches.first.flatMap { matches.count == 1 && counts[$0] == 1 ? $0 : nil }
            return PostureSample(time: time, track: track, joints: body.joints, size: size)
        }
    }

    /// Hold the most recent reading for up to 200 ms. Discard immediately
    /// on a tile replacement or jump, even between inference passes.
    func sample(at time: Double, faces: [FaceSample], measure: () -> [PostureSample]) -> [PostureSample] {
        guard time.isFinite, time >= 0 else { return [] }
        if time >= sampledAt && time - sampledAt < 0.2 - 1e-8 {
            if previousFaces.count != faces.count || faces.contains(where: { face in
                guard let old = previousFaces[face.id] else { return true }
                let overlap = old.intersection(face.box)
                return overlap.width * overlap.height < 0.5 * max(old.width * old.height, face.box.width * face.box.height)
            }) {
                cached = []
            }
            return cached
        }
        sampledAt = time
        previousFaces = [:]
        for face in faces { previousFaces[face.id] = face.box }
        cached = measure()
        return cached
    }
}
