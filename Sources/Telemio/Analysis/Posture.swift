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
    var context: [SceneContext.Cue]? = nil
    var isStable: Bool {
        guard let context else { return true }
        for cue in context where cue.interrupts { return false }
        return true
    }

    /// Single-pass index lookup avoiding FaceSample/PostureSample copies and ARC traffic.
    @inline(__always)
    func matchedFaceIndex(in frame: AnalysisFrame) -> Int? {
        guard let id = track else { return nil }
        let age = frame.time - time
        guard age >= 0 && age <= 0.201 else { return nil }
        var faceIdx = -1
        let faces = frame.faces
        for i in faces.indices {
            if faces[i].id == id {
                if faceIdx >= 0 { return nil }
                faceIdx = i
            }
        }
        guard faceIdx >= 0 else { return nil }
        let quality = faces[faceIdx].quality
        let box = faces[faceIdx].box
        guard quality >= 0.5 && quality <= 1 && box.width > 0 && box.height > 0 else { return nil }
        var poseMatches = 0
        let poses = frame.poses
        for i in poses.indices {
            if poses[i].track == id {
                poseMatches &+= 1
                if poseMatches > 1 { return nil }
            }
        }
        return poseMatches == 1 ? faceIdx : nil
    }

    /// A timestamp cached by Vision may appear in several consecutive frames.
    /// Drop ambiguous, low-quality, stale or mismatched observations immediately.
    func matchedFace(in frame: AnalysisFrame) -> FaceSample? {
        guard let idx = matchedFaceIndex(in: frame) else { return nil }
        return frame.faces[idx]
    }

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

    init(restoredTime time: Double, track: Int?, shoulderTilt: Double?,
         joints: [Joint: CGPoint], context: [SceneContext.Cue]?) {
        self.time = time
        self.track = track
        self.shoulderTilt = shoulderTilt
        self.joints = joints
        self.context = context
    }
}

/// One instance per serial video stream. Never queues or retains a pixel buffer.
final class PostureDetector {
    private var request = VNDetectHumanBodyPoseRequest()
    private let preference: FaceDetector.ComputePreference
    private var mayRetryWithoutPreference = false
    private let scene = SceneContext()
    private(set) var requests = 0
    private(set) var failures = 0
    private(set) var lastVisionCode: Int?
    private var sampledAt = -Double.infinity
    private var cached: [PostureSample] = []
    private var previousFaces: [Int: CGRect] = [:]

    init(preference: FaceDetector.ComputePreference = .automatic) {
        self.preference = preference
        if let device = FaceDetector.preferredComputeDevice(preference, for: request) {
            request.setComputeDevice(device, for: .main)
            mayRetryWithoutPreference = true
        }
    }

    func reset() {
        scene.reset()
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
            requests += 1
            do {
                do { try handler.perform([request]) }
                catch {
                    guard mayRetryWithoutPreference else { throw error }
                    mayRetryWithoutPreference = false
                    request = VNDetectHumanBodyPoseRequest()
                    try VNImageRequestHandler(cvPixelBuffer:buffer,orientation:orientation).perform([request])
                }
            } catch {
                failures += 1
                let failure = error as NSError
                if failure.domain == VNErrorDomain { lastVisionCode = failure.code }
                return []
            }
            let bodies = Self.extractBodies(from: request.results ?? [])
            let poses = Self.associate(bodies, faces: faces, at: time, size: size)
            return scene.inspect(buffer, orientation: orientation, at: time, faces: faces, poses: poses)
        }
    }

    static func extractBodies(from observations: [VNHumanBodyPoseObservation]) -> [Body] {
        observations.compactMap { observation -> Body? in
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
    }

    func retryFraming(_ crop: CGImage, face: FaceSample, at time: Double) -> PostureSample? {
        guard failures == 0, let layout = ShoulderFraming(width: crop.width, height: crop.height) else { return nil }
        requests += 1
        do { return try layout.measure(crop, face: face, time: time, preference: preference) }
        catch {
            failures += 1
            lastVisionCode = (error as NSError).code
            return nil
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
            let track = matches.first.flatMap { id -> Int? in
                guard matches.count == 1, counts[id] == 1,
                      let face = faces.first(where: { $0.id == id }), (0.5...1).contains(face.quality) else { return nil }
                return id
            }
            return PostureSample(time: time, track: track, joints: body.joints, size: size)
        }
    }

    /// Hold the most recent reading for up to 200 ms. Discard immediately
    /// on a tile replacement or jump, even between inference passes.
    func sample(at time: Double, faces: [FaceSample], measure: () -> [PostureSample]) -> [PostureSample] {
        guard time.isFinite, time >= 0 else { return [] }
        if time >= sampledAt && time - sampledAt < 0.2 - 1e-8 {
            let stable = Set(faces.compactMap { face -> Int? in
                guard let old = previousFaces[face.id], (0.5...1).contains(face.quality) else { return nil }
                let overlap = old.intersection(face.box)
                guard overlap.width * overlap.height >= 0.5 * max(old.width * old.height, face.box.width * face.box.height)
                    else { return nil }
                return face.id
            })
            let changed = stable.count != previousFaces.count || stable.count != faces.count
            cached.removeAll { pose in
                guard let track = pose.track else { return changed }
                return !stable.contains(track)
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
